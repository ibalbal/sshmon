import AppKit
import SSHMonCore

enum MacAttachmentTrigger { case selection, request }

enum MacSessionError: LocalizedError {
    case changed, unavailable, archive, busy
    var errorDescription: String? {
        switch self {
        case .changed: "会话已变化，未执行。"
        case .unavailable: "无法连接到原主机。请检查节点或主机配置。"
        case .archive: "无法读取原存档，请刷新列表。"
        case .busy: "正在处理此会话，请稍后重试。"
        }
    }
}

struct MacSessionTarget {
    let row: TerminalSessionRow
    let catalog: MacSessionCatalog
    let core: TerminalSessionCore?
    let identity: TerminalAttachmentIdentity?
}

extension AppModel {
    func managementTarget(_ row: TerminalSessionRow) -> MacSessionTarget {
        let core = row.removalFailure == nil ? row.openTab.flatMap(directoryCore) : pendingRemoval(for: row.id)?.core
        return .init(row: row, catalog: sessionCatalog, core: core, identity: core?.currentAttachmentIdentity)
    }

    /// A prompt is bound to the original login, pane, attachment and host process.
    /// A host-only row has no Core, so the PTY key and shell generation identify it.
    func requestManagement(_ action: TerminalSessionAction, row: TerminalSessionRow, in window: NSWindow?) {
        guard row.actions.contains(action), trustedIdentityProvider.activeLogin != nil else { return }
        let target = managementTarget(row)
        let title = sessionName(row)
        let submit: @MainActor (String?) -> Void = { [weak self, weak window] name in
            Task { @MainActor [weak self] in
                guard let self, self.sessionCatalog === target.catalog else { return }
                let catalog = target.catalog
                do {
                    try await self.manage(action, target: target, name: name, in: window)
                } catch {
                    let reason = (error as? AirTTYConnError)?.message ?? error.localizedDescription
                    catalog.denials[row.id] = .init(reason: reason)
                    catalog.notice = reason
                    if let ref = row.openTab, self.directoryCore(ref) === target.core {
                        self.directoryPane(ref)?.showStatusToast(reason)
                        self.directoryLocalPane(ref)?.host.showStatusToast(reason)
                    }
                }
            }
        }
        func promptWindow() -> NSWindow {
            terminalCloseConfirmation.resolveVisibleWindow(preferred: window) ?? workbenchRouter.ensureWindow().window
        }
        let alert: NSAlert
        switch action {
        case .forgetHistory:
            alert = MacTerminalCloseConfirmation.makeForgetAlert(
                title: title, hasLiveSessions: row.liveness == .live)
        case .terminate, .revokeShare:
            alert = NSAlert()
            alert.alertStyle = .warning
            let revoke = action == .revokeShare
            alert.messageText = revoke ? "撤销「\(title)」所属的共享？" : "结束会话「\(title)」？"
            alert.informativeText = revoke
                ? "此共享下的所有访客都会立即断开，无法再通过它访问。"
                : "宿主进程将结束，所有设备都会断开，本机历史将删除。未保存的工作可能丢失。"
            let stop = alert.addButton(withTitle: revoke ? "撤销共享" : "结束会话")
            stop.hasDestructiveAction = true
            stop.keyEquivalent = ""
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        case .rename:
            alert = NSAlert()
            alert.messageText = "重命名会话"
            alert.informativeText = "名称最多 64 个字符。留空恢复默认名称。"
            let field = NSTextField(string: title)
            field.frame.size = NSSize(width: 280, height: 28)
            field.setAccessibilityLabel("会话名称")
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "保存").keyEquivalent = "\r"
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            terminalCloseConfirmation.presentManagement(alert, in: promptWindow()) {
                submit(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return
        default:
            submit(nil)
            return
        }
        terminalCloseConfirmation.presentManagement(alert, in: promptWindow()) { submit(nil) }
    }

    func manage(_ action: TerminalSessionAction, target: MacSessionTarget, name: String? = nil,
                in window: NSWindow? = nil) async throws {
        let row = target.row
        let catalog = target.catalog
        guard sessionCatalog === catalog, let local = trustedIdentityProvider.selfNodeID,
              row.actions.contains(action) else { throw MacSessionError.changed }
        guard catalog.running.insert(row.id).inserted else { throw MacSessionError.busy }
        defer { catalog.running.remove(row.id) }
        catalog.denials[row.id] = nil
        catalog.notice = nil
        let preferred = workbenchWindow(for: window)
        let read: AirTTYCheckpointRead?
        switch action {
        case .attach, .viewHistory, .forgetHistory, .terminate: read = try await unopenedArchive(row)
        default: read = nil
        }
        // Peer lists are pull-only. An old menu snapshot cannot authorize a new generation.
        if [.terminate, .rename, .revokeShare].contains(action), case .hosted(_, let node, _) = row.id {
            guard sessionCatalog === catalog, await refreshSessions(on: node) else { throw MacSessionError.unavailable }
        }
        guard sessionCatalog === catalog, !isShuttingDown,
              let current = directoryRows.first(where: { $0.id == row.id }),
              current.actions.contains(action), row.openTab == current.openTab,
              current.hostInfo?.shellGeneration == row.hostInfo?.shellGeneration,
              current.hostInfo?.opener.shareID == row.hostInfo?.opener.shareID,
              current.checkpoint?.sessionID == row.checkpoint?.sessionID,
              managementTarget(current).core === target.core,
              target.core?.currentAttachmentIdentity == target.identity else { throw MacSessionError.changed }
        switch action {
        case .focus:
            guard let ref = row.openTab else { throw MacSessionError.changed }
            try focusDirectoryTab(ref, in: preferred)
            return
        case .viewHistory, .attach:
            try await openDirectorySession(current, read: read, action: action, in: preferred)
        case .reconnectNew:
            guard let server = serverID(for: current), server == WorkbenchNodeItem.localMacNodeID || states[server] != nil
            else { throw MacSessionError.unavailable }
            try await startShellReplacing(current.openTab, on: server, in: preferred)
        case .detach, .closeDisplay:
            guard let ref = row.openTab, let core = target.core else { throw MacSessionError.changed }
            if let pane = directoryPane(ref) {
                await pane.detachSinglePane()
            } else {
                await core.detach()
            }
            guard directoryCore(ref) === core else { throw MacSessionError.changed }
            removeDirectoryDisplay(ref)
        case .forgetHistory, .retryRemoval:
            try await removeSessionHistory(current, read: read, target: target.core, action: action)
        case .terminate, .rename, .revokeShare:
            guard case .hosted(_, let node, let pty) = row.id, let service = connectionService?.ptySessions
            else { throw MacSessionError.unavailable }
            let peer = node == local ? nil : node
            switch action {
            case .rename:
                guard let name, name.unicodeScalars.count <= 64 else {
                    throw AirTTYConnError(code: .invalidRequest, message: "名称不能超过 64 个字符。")
                }
                _ = try await service.rename(ptySessionID: pty, name: name, peerNodeID: peer)
            case .terminate:
                try await service.terminate(ptySessionID: pty, peerNodeID: peer)
                guard sessionCatalog === catalog else { return }
                if current.callerRole == .owner && current.hostInfo?.opener.kind == .share {
                    // Visitor sessions never own local checkpoints or pending removal permits.
                    // Release ONLY the confirmed watch attachment and remove its display.
                    if let ref = current.openTab, let core = target.core, directoryCore(ref) === core {
                        if let pane = directoryPane(ref) {
                            await pane.detachSinglePane()
                        } else {
                            await core.detach()
                        }
                        guard sessionCatalog === catalog, directoryCore(ref) === core else { return }
                        removeDirectoryDisplay(ref)
                    }
                } else {
                    try await removeSessionHistory(current, read: read, target: target.core, action: action)
                }
            case .revokeShare:
                guard let share = current.hostInfo?.opener.shareID else { throw MacSessionError.changed }
                try await meshController.client.revokeShare(shareID: share)
                await meshController.refreshStatusSilently()
            default: throw MacSessionError.changed
            }
        }
        guard sessionCatalog === catalog else { return }
        await readSessionArchives()
        if case .hosted(_, let node, _) = row.id, sessionCatalog === catalog { await refreshSessions(on: node) }
    }

    private func focusDirectoryTab(_ ref: TerminalOpenTabRef, in preferred: WorkbenchWindowController?) throws {
        guard directoryCore(ref) != nil else { throw MacSessionError.changed }
        // Commit the leaf selection before any window is brought forward.
        let leaf = directoryPane(ref)
        let local = directoryLocalPane(ref)
        if let leaf { session(byTabID: ref.tabID)?.splitContainer.focus(leaf.id, makeFirstResponder: false) }
        if let local { workbenchApp.localTabs[ref.tabID]?.focus(local.id, makeFirstResponder: false) }
        if focusDisplayedWorkbenchTerminal(tabID: ref.tabID, paneID: leaf?.id ?? local?.id) { return }
        if let owner = workspaceWindows.first(where: { $0.hasOpenTab(ref.tabID) }) {
            owner.selectTab(ref.tabID)
            owner.bringToFront()
        } else {
            let controller = workbenchRouter.ensureWindow(preferred: preferred)
            let node = session(byTabID: ref.tabID)?.server.id ?? WorkbenchNodeItem.localMacNodeID
            selectWorkbenchSession(nodeID: node, sessionID: ref.tabID, in: controller)
        }
        leaf?.terminal.requestFocusWhenAttached()
    }

    private func localInitialControlClaimPolicy(
        for row: TerminalSessionRow,
        action: TerminalSessionAction
    ) -> InitialControlClaimPolicy {
        guard action == .attach,
              let hostInfo = row.hostInfo,
              hostInfo.opener.kind != .share else {
            return .never
        }
        return .ifUncontrolled
    }

    private func openDirectorySession(_ row: TerminalSessionRow, read: AirTTYCheckpointRead?,
                                      action: TerminalSessionAction, in preferred: WorkbenchWindowController?) async throws {
        let isSharedGuest = (row.callerRole == .owner && row.hostInfo?.opener.kind == .share)
        if let ref = row.openTab {
            guard let core = directoryCore(ref) else { throw MacSessionError.changed }
            let paneIsSharedGuest = directoryLocalPane(ref)?.isSharedGuestSession
                ?? directoryPane(ref)?.isSharedGuestSession
                ?? false
            guard paneIsSharedGuest == isSharedGuest else { throw MacSessionError.changed }
            if core.isAwaitingDeferredAttach {
                if let localPane = directoryLocalPane(ref) {
                    let policy = localInitialControlClaimPolicy(for: row, action: action)
                    guard await localPane.attachIfDeferred(initialControlClaim: policy) != .revoked else {
                        throw MacSessionError.changed
                    }
                } else {
                    guard await core.attachIfDeferred() != .revoked else { throw MacSessionError.changed }
                }
            } else if case .hosted(_, _, let pty) = row.id, core.directoryState == .failed || core.directoryState == .disconnected {
                let confirmed: AirTTYConfirmedControl? = (!isSharedGuest && core.hostedPTYSessionID == pty)
                    ? AirTTYConfirmedControl(delivered: core.state.controlState, latest: core.state.controlState) : nil
                let decision = AirTTYPTYControlState.resume(
                    ptySessionID: pty, resumeOffset: 0, archive: nil, confirmed: confirmed)
                if let pane = directoryPane(ref) {
                    pane.startRestored(read: nil, intent: .restore(decision.resume), restorationMode: .automatic)
                } else {
                    directoryLocalPane(ref)?.attachExisting(
                        ptySessionID: pty,
                        initialControlClaim: localInitialControlClaimPolicy(for: row, action: action)
                    )
                }
            } else { throw MacSessionError.changed }
            try focusDirectoryTab(ref, in: preferred)
            return
        }
        guard let server = serverID(for: row), connectionService != nil else { throw MacSessionError.unavailable }
        // An archive reopens as the pane it was: the checkpoint carries the pane's UUID.
        let id = (!isSharedGuest ? row.checkpoint.map { TerminalPaneID($0.sessionID) } : nil) ?? TerminalPaneID()
        guard remoteTab(containingPane: id) == nil,
              workbenchApp.localPTYSessions[id] == nil else { throw MacSessionError.changed }
        let mode: TerminalRestorationMode
        let intent: AirTTYTerminalOpenIntent
        let pty: String?
        let leafRead: AirTTYCheckpointRead?
        switch row.id {
        case .hosted(_, let node, let key):
            guard hostNode(for: server) == node else { throw MacSessionError.unavailable }
            let effectiveRead = isSharedGuest ? nil : read
            let decision = AirTTYPTYControlState.resume(
                ptySessionID: key, resumeOffset: 0, archive: effectiveRead?.checkpoint, confirmed: nil)
            pty = key
            intent = .restore(decision.resume)
            mode = action == .attach ? .automatic : .deferredAttach
            leafRead = (isSharedGuest || decision.screen == nil) ? nil : effectiveRead
        case .direct:
            pty = nil
            intent = .new
            mode = .historyOnly
            leafRead = read
        }
        let local = server == WorkbenchNodeItem.localMacNodeID
        let initialControlClaim: InitialControlClaimPolicy = (local && !isSharedGuest)
            ? localInitialControlClaimPolicy(for: row, action: action)
            : .never
        let leaf = MacColdRestorePlan.LeafPlan(sessionID: id, serverID: server, isLocal: local, instanceNumber: 1,
            splitPaneSlot: 0, localDirectory: leafRead?.checkpoint?.workingDirectory, checkpointRead: leafRead,
            openIntent: intent, restorationMode: mode, ptySessionID: pty,
            initialControlClaim: initialControlClaim, isSharedGuestSession: isSharedGuest)
        let ref: TerminalOpenTabRef
        if local {
            guard let tabID = restoreLocalLeaf(leaf, trigger: .request) else { throw MacSessionError.changed }
            ref = .init(tabID: tabID, paneID: id)
        } else {
            guard let pane = makeTerminalSession(for: server, explicitID: id, isSharedGuestSession: isSharedGuest) else {
                throw MacSessionError.unavailable
            }
            pane.attachmentTrigger = .request
            pane.startRestored(read: leafRead, intent: intent, restorationMode: mode)
            ref = .init(tabID: pane.tabID, paneID: pane.id)
        }
        try focusDirectoryTab(ref, in: preferred)
        persistWorkspaceLayoutManifest()
    }

    func canTerminateSharedGuestPane(_ paneID: TerminalPaneID) -> Bool {
        directoryRows.contains { $0.openTab?.paneID == paneID && $0.actions.contains(.terminate) }
    }

    func requestTerminateSharedGuestPane(_ paneID: TerminalPaneID, in window: NSWindow?) {
        guard let row = directoryRows.first(where: {
            $0.openTab?.paneID == paneID && $0.actions.contains(.terminate)
        }) else {
            let reason = "访客会话已结束或不可中断。"
            sessionCatalog.notice = reason
            if let local = workbenchApp.localPTYSessions[paneID] {
                local.host.showStatusToast(reason)
            } else if let remote = remoteTab(containingPane: paneID)?.splitContainer.session(for: paneID) {
                remote.showStatusToast(reason)
            }
            return
        }
        requestManagement(.terminate, row: row, in: window)
    }

    private func unopenedArchive(_ row: TerminalSessionRow) async throws -> AirTTYCheckpointRead? {
        guard row.openTab == nil, let ref = row.checkpoint, sessionCatalog.pending[row.id] == nil else { return nil }
        let node: String?
        switch row.id {
        case .hosted(_, let host, _): node = host
        case .direct: node = trustedIdentityProvider.selfNodeID
        }
        guard let context = trustedIdentityProvider.checkpointContext(hostNodeID: node, serverID: ref.serverID),
              let access = terminalCheckpointStore.access(for: context),
              let read = try await terminalCheckpointStore.load(sessionID: ref.sessionID, using: access),
              let cp = read.checkpoint, TerminalCheckpointRef(cp) == ref else { throw MacSessionError.archive }
        return read
    }

    private func removeSessionHistory(_ row: TerminalSessionRow, read: AirTTYCheckpointRead?,
                                      target: TerminalSessionCore?, action: TerminalSessionAction) async throws {
        let catalog = sessionCatalog
        let pending = pendingRemoval(for: row.id)
        let ref = pending?.tab ?? row.openTab
        let core: TerminalSessionCore
        if let existing = pending?.core ?? target {
            core = existing
        } else if let read, let cp = read.checkpoint,
                  let context = trustedIdentityProvider.checkpointContext(hostNodeID: cp.hostNodeID, serverID: cp.serverID) {
            core = TerminalSessionCore(id: cp.sessionID, transport: ArchiveTransport(), appearance: terminalAppearanceStore,
                checkpoints: terminalCheckpointStore, checkpointing: context,
                hostingResolver: MacTerminalHostingResolver(isDirectDaemon: false),
                restoring: read, restorationMode: .historyOnly, opening: .new, initialSize: .init(cols: 80, rows: 24))
        } else if row.checkpoint == nil && action == .terminate { return }
        else { throw MacSessionError.archive }
        let outcome: TerminalForgetOutcome
        if let ref, let pane = directoryPane(ref), pane.core === core {
            outcome = await pane.forgetHistoryOnly()
        } else {
            outcome = await core.forget(.historyOnly)
        }
        guard catalog === sessionCatalog else { return }
        switch outcome {
        case .forgotten:
            catalog.pending[row.id] = nil
            if let ref, directoryCore(ref) === core { removeDirectoryDisplay(ref) }
        case .removalFailed(let confirmed):
            let exited = confirmed || action == .terminate || row.removalFailure?.hostExitConfirmed == true
            catalog.pending[row.id] = .init(core: core, failure: .init(hostExitConfirmed: exited),
                                             tab: ref, serverID: pending?.serverID ?? row.serverID)
        default: throw MacSessionError.changed
        }
    }

    func removeDirectoryDisplay(_ ref: TerminalOpenTabRef) {
        if let pane = directoryPane(ref), let root = session(byTabID: ref.tabID) {
            if root.splitContainer.hasSplits {
                root.splitContainer.removeForgottenPane(pane.id)
                persistWorkspaceLayoutManifest()
                notifyWorkspaceSessionsChanged()
            } else { removeSettledRemoteTab(ref.tabID) }
        } else if let local = directoryLocalPane(ref) {
            settleLocalPTYForgetOutcome(.forgotten, sessionID: local.id)
        }
    }
}

/// An unopened checkpoint is erased through its authorized, unstarted history Core.
private final class ArchiveTransport: TerminalPTYTransport {
    var events: AsyncStream<AirTTYTerminalEvent> { AsyncStream { $0.finish() } }
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { .revoked }
    func write(_ data: Data, token: TerminalWriteToken) async {}
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool { false }
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { false }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { false }
    func reconnectNow() async {}
    func detach() async {}
    func close() async {}
}
