import SSHMonCore
import SwiftUI

extension WorkbenchSidebarView {
    @ViewBuilder var locations: some View {
        let catalog = model.sessionCatalog
        let rows = model.managedRows.filter { row in
            if let tab = row.openTab { return !ownedSessionIDs.contains(tab.tabID) }
            return true
        }
        let locations = Set(nodes.map(\.id))
        let grouped = Dictionary(grouping: rows) { row in
            model.sessionLocation(for: row).flatMap { locations.contains($0) ? $0 : nil }
        }
        let sessions = Dictionary(uniqueKeysWithValues: nodes.flatMap(\.sessions).map { ($0.id, $0) })
        nodesHeader.padding(.horizontal, 7).padding(.top, 12)
        let notice = catalog.notice.flatMap { text in
            rows.contains { $0.lastDenial?.reason == text && model.sessionLocation(for: $0).map(expanded.contains) == true } ? nil : text
        }
        if let message = catalog.archiveError ?? notice {
            Label(message, systemImage: "exclamationmark.circle").font(.callout)
            if catalog.archiveError != nil {
                Button("重新读取历史") { Task { await model.readSessionArchives() } }
            }
        }
        ForEach(nodes) { node in
            let items = grouped[node.id] ?? []
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(node.id) }, set: { show in
                if show { expanded.insert(node.id) } else { expanded.remove(node.id) }
            })) {
                sessionList(for: node, rows: items, sessions: sessions)
            } label: {
                WorkbenchSidebarNodeRow(
                    node: node, sessionCount: items.count,
                    isSelected: selectedBotID == nil && selectedNodeID == node.id,
                    onSelectNode: { onSelectNode(node.id) },
                    onInstantNewShell: { onInstantNewShellForNode(node.id) },
                    onDispatchBot: { onCreateBot(node.id) },
                    onOpenSFTP: { onOpenSFTPForNode(node.id) },
                    onEditNode: { onEditNode(node.id) },
                    onOpenInNewWindow: { onOpenNodeInNewWindow(node.id) })
            }
        }
        // A removed server can still own a running process. Never label it as a
        // local shell or offer to create a new shell without a server configuration.
        ForEach(grouped[nil] ?? []) { row in
            VStack(alignment: .leading) {
                Label(model.locationName(for: row), systemImage: "desktopcomputer")
                sessionLine(row, items: sessions)
            }
        }
    }

    @ViewBuilder private func sessionList(for node: WorkbenchNodeItem, rows: [TerminalSessionRow],
                                          sessions items: [UUID: WorkbenchSessionItem]) -> some View {
        let host = model.hostNode(for: node.id)
        let local = model.trustedIdentityProvider.selfNodeID
        let peer = host.flatMap { model.sessionPeers[$0] }
        let catalog = model.sessionCatalog
        let ordered = sessionSortMode == .byStatus ? rows.sorted {
            rank($0, items: items) < rank($1, items: items)
        } : rows
        if host == nil || model.trustedIdentityProvider.activeLogin == nil {
            Text("登录并验证设备后可管理会话。").font(.callout)
        } else if peer?.isSharedWithMe == true {
            Text("共享节点的会话可在标签栏切换。").font(.callout)
        } else if let host {
            WorkbenchSessionList(rows: ordered, loading: catalog.requests[host] != nil,
                offline: host != local && peer?.online != true, error: catalog.errors[host],
                refresh: {
                    Task {
                        if host != local { await model.meshController.refreshStatusSilently() }
                        await model.refreshSessions(on: host)
                    }
                },
                create: { onInstantNewShellForNode(node.id) }
            ) { row in
                sessionLine(row, items: items)
            }
            .task(id: LocationRequest(host: host, online: peer?.online, login: model.trustedIdentityProvider.activeLogin,
                                      tabs: ordered.compactMap { $0.openTab?.tabID }.sorted { $0.uuidString < $1.uuidString })) {
                await model.readSessionArchives()
                await model.refreshSessions(on: host)
            }
        }
    }

    private func sessionLine(_ row: TerminalSessionRow, items: [UUID: WorkbenchSessionItem]) -> WorkbenchSessionLine {
        let tab = row.openTab?.tabID
        let item = tab.flatMap { items[$0] }
        let core = row.openTab.flatMap(model.directoryCore)
        let focused = tab.flatMap { model.session(byTabID: $0)?.splitContainer.focusedSession?.sessionID }
        var display: WorkbenchSessionRowContent.Display?
        if let ref = row.openTab {
            let role: AirTTYPTYControlState.Role? = core?.currentAttachmentIdentity == nil ? nil : core?.state.controlState?.role
            display = .init(title: model.directoryDisplayTitle(ref), directory: model.directoryWorkingDirectory(ref),
                            role: role, activity: activityLabel(for: item))
        }
        let content = WorkbenchSessionRowContent(row: row, display: display)
        return WorkbenchSessionLine(content: content,
            selected: selectedBotID == nil && tab != nil && selectedSessionID == tab && row.openTab?.paneID == focused,
            busy: model.sessionCatalog.running.contains(row.id), commands: model.commands(for: row, in: owner?.window),
            close: item.map { session in { onCloseSession(session.nodeID, session.id) } })
    }

    /// Agent attention only. Connection and control state come from the Directory row.
    private func activityLabel(for item: WorkbenchSessionItem?) -> String? {
        guard let item else { return nil }
        var labels = [String]()
        if item.isWaitingApproval || item.turnState == .working || item.isCompletedUnread {
            labels.append(item.localizedStatusLabel)
        }
        if item.hasUnreadOutput { labels.append("有未读输出") }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    private struct LocationRequest: Equatable {
        let host: String
        let online: Bool?
        let login: CheckpointLogin?
        let tabs: [UUID]
    }

    private func rank(_ row: TerminalSessionRow, items: [UUID: WorkbenchSessionItem]) -> Int {
        if row.removalFailure != nil { return -1 }
        if case .ended = row.liveness { return 7 }
        return row.openTab.flatMap { items[$0.tabID]?.statusSortRank } ?? 6
    }
}
