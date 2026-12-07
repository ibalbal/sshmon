import AppKit
import Foundation
import SSHMonCore

extension WorkspaceWindowController {
    // MARK: - Open / Merge Terminal & SFTP

    func openTerminal(for hostID: UUID, session explicitSession: SSHTerminalSession? = nil, focus: Bool = true) {
        guard model.states[hostID] != nil else { return }
        hasCleanedUp = false
        isForceClosing = false

        let target: SSHTerminalSession
        if let explicitSession {
            target = explicitSession
            if !openTabs.contains(where: { $0.id == explicitSession.id }) {
                openTabs.append(explicitSession)
            }
        } else if let existingInWindow = openTabs.first(where: { $0.id == model.activeTerminalByHost[hostID] && $0.server.id == hostID })
            ?? openTabs.first(where: { $0.server.id == hostID }) {
            target = existingInWindow
        } else if let created = model.obtainTerminalSessionForWorkspace(hostID: hostID, in: self) {
            target = created
            if !openTabs.contains(where: { $0.id == target.id }) {
                openTabs.append(target)
            }
        } else {
            return
        }

        currentHostID = hostID
        terminalSession?.isPresented = false
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
        terminalSession = target
        target.isPresented = true
        model.setActiveTerminalTab(target.id)

        if sftpSession != nil, sftpSession?.server.id != hostID,
           let nextSFTP = model.sftpSession(for: hostID) {
            sftpSession?.isPresented = false
            sftpSession = nextSFTP
            nextSFTP.isPresented = true
            nextSFTP.activate()
        }

        presentWindow(focusTerminal: false)
        target.activate(in: window, focus: focus)
        window.contentView?.layoutSubtreeIfNeeded()
        if focus {
            let focusTarget = target.splitContainer.displaySession
            window.makeFirstResponder(focusTarget.terminal)
        }
    }

    func openSFTP(for hostID: UUID, session explicitSession: SSHSFTPSession? = nil, focus: Bool = true) {
        guard model.states[hostID] != nil else { return }
        hasCleanedUp = false
        isForceClosing = false

        guard let resolved = explicitSession ?? model.sftpSession(for: hostID) else { return }
        currentHostID = hostID
        sftpSession?.isPresented = false
        sftpSession = resolved
        resolved.isPresented = true

        if let hostTab = openTabs.first(where: { $0.id == model.activeTerminalByHost[hostID] && $0.server.id == hostID })
            ?? openTabs.first(where: { $0.server.id == hostID }) {
            terminalSession?.isPresented = false
            terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
            terminalSession = hostTab
            hostTab.isPresented = true
            model.setActiveTerminalTab(hostTab.id)
        }

        presentWindow(focusTerminal: false)
        resolved.activate()
    }

    func selectTab(_ tabID: UUID) {
        guard let target = openTabs.first(where: { $0.id == tabID }) else { return }
        currentHostID = target.server.id
        terminalSession?.isPresented = false
        terminalSession?.splitContainer.syncInputFocus(windowIsKey: false)
        terminalSession = target
        target.isPresented = true
        model.setActiveTerminalTab(target.id)

        if sftpSession != nil, sftpSession?.server.id != target.server.id,
           let switchedSFTP = model.sftpSession(for: target.server.id) {
            sftpSession?.isPresented = false
            sftpSession = switchedSFTP
            switchedSFTP.isPresented = true
            switchedSFTP.activate()
        }

        syncWorkspaceUI(animated: false)
        target.activate(in: window, focus: true)
    }

    func addSameServerTab(initialDirectory: String? = nil) {
        let hostID = terminalSession?.server.id ?? currentHostID
        guard let created = model.createAdditionalTerminalSession(for: hostID) else { return }
        if let initialDirectory, !initialDirectory.isEmpty {
            created.queueInitialDirectory(initialDirectory)
        }
        if let lastIdx = openTabs.lastIndex(where: { $0.server.id == hostID }) {
            openTabs.insert(created, at: lastIdx + 1)
        } else {
            openTabs.append(created)
        }
        selectTab(created.id)
    }

    func openTabInCurrentDirectory(from sourceTabID: UUID) {
        let sourceTab = openTabs.first(where: { $0.id == sourceTabID }) ?? terminalSession
        let hostID = sourceTab?.server.id ?? currentHostID
        guard let created = model.createAdditionalTerminalSession(for: hostID) else { return }
        if let dir = sourceTab?.currentWorkingDirectoryForNewTab {
            created.queueInitialDirectory(dir)
        }
        if let sourceIdx = openTabs.firstIndex(where: { $0.id == sourceTabID }) {
            openTabs.insert(created, at: sourceIdx + 1)
        } else if let lastIdx = openTabs.lastIndex(where: { $0.server.id == hostID }) {
            openTabs.insert(created, at: lastIdx + 1)
        } else {
            openTabs.append(created)
        }
        selectTab(created.id)
    }

    func openServerTab(_ serverID: UUID) {
        openTerminal(for: serverID, focus: true)
    }

    func stepTab(by delta: Int) {
        guard openTabs.count > 1 else { return }
        let currentIdx = terminalSession.flatMap { active in openTabs.firstIndex(where: { $0.id == active.id }) } ?? 0
        let nextIdx = (currentIdx + delta % openTabs.count + openTabs.count) % openTabs.count
        let target = openTabs[nextIdx]
        target.splitContainer.markAllRead()
        selectTab(target.id)
    }

    func selectTabAtShortcutIndex(_ oneBased: Int) {
        guard !openTabs.isEmpty, (1...9).contains(oneBased) else { return }
        let targetIdx = oneBased == 9 ? (openTabs.count - 1) : (oneBased - 1)
        guard openTabs.indices.contains(targetIdx) else { return }
        let target = openTabs[targetIdx]
        target.splitContainer.markAllRead()
        selectTab(target.id)
    }

    func toggleSFTP() {
        if sftpSession != nil {
            collapseSFTP()
        } else {
            openSFTP(for: terminalSession?.server.id ?? currentHostID)
        }
    }

    func toggleMonitorCollapsed() {
        guard terminalSession != nil || sftpSession != nil else { return }
        monitorCollapsed.toggle()
        persistColumnLayout()
        syncWorkspaceUI(animated: false)
    }

    func applyAdjustedColumnWidths(monitor nextMonitor: CGFloat?, sftp nextSFTP: CGFloat?) {
        var changed = false
        if !monitorCollapsed, let nextMonitor, nextMonitor >= 210 {
            let clamped = min(440, nextMonitor)
            if customMonitorWidth != clamped {
                customMonitorWidth = clamped
                changed = true
            }
        }
        if let nextSFTP, nextSFTP >= ServerDetailLayout.minimumSFTPWidth {
            if sftpWidth != nextSFTP {
                sftpWidth = nextSFTP
                changed = true
            }
        }
        if changed {
            persistColumnLayout()
        }
    }

    func persistColumnLayout() {
        guard !model.isDemo else { return }
        model.defaults.set(Double(sftpWidth), forKey: Self.sftpWidthDefaultsKey)
        if let customMonitorWidth {
            model.defaults.set(Double(customMonitorWidth), forKey: Self.monitorWidthDefaultsKey)
        } else {
            model.defaults.removeObject(forKey: Self.monitorWidthDefaultsKey)
        }
        model.defaults.set(monitorCollapsed, forKey: Self.monitorCollapsedDefaultsKey)
    }

    /// Prompts for confirmation when closing an individual tab with active connections,
    /// since window-close detaches while tab-close explicitly stops that session.
    func requestCloseTab(_ tabID: UUID) {
        guard let target = openTabs.first(where: { $0.id == tabID }) else { return }
        let activeCount = target.splitContainer.activeConnectionCount
        guard activeCount > 0, window.isVisible else {
            closeTab(tabID)
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("停止并关闭「%@」？", target.tabServerTitle)
        alert.informativeText = activeCount > 1
            ? lang.trFormat("该标签包含 %lld 个活跃终端分屏。关闭标签会终止这些会话；直接关闭窗口则仅分离界面并保持后台运行。", activeCount)
            : lang.tr("关闭此标签会终止当前终端会话；直接关闭窗口则仅分离界面并保持后台运行。")
        let stopButton = alert.addButton(withTitle: lang.tr("停止并关闭"))
        stopButton.hasDestructiveAction = true
        alert.addButton(withTitle: lang.tr("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.closeTab(tabID)
        }
    }

    func closeTab(_ tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let removed = openTabs.remove(at: idx)
        removed.isPresented = false
        removed.inputFocused = false
        removed.stop()
        model.removeIdleDuplicateSessionIfUnused(tabID)

        if openTabs.isEmpty {
            terminalSession = nil
            window.makeFirstResponder(nil)
            if sftpSession != nil {
                syncWorkspaceUI(animated: false)
            } else {
                detachAndCloseWindow()
            }
            return
        }
        if terminalSession?.id == tabID {
            let next = openTabs[min(max(0, idx - 1), openTabs.count - 1)]
            selectTab(next.id)
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func collapseTerminal() {
        if sftpSession != nil {
            // SFTP remains active: disconnect/hide terminal tabs or keep SFTP open
            for tab in openTabs {
                tab.isPresented = false
                tab.splitContainer.syncInputFocus(windowIsKey: false)
            }
            terminalSession = nil
            window.makeFirstResponder(nil)
            syncWorkspaceUI(animated: false)
        } else {
            // Terminal-only workspace: minimize to macOS Dock keeping sessions alive!
            window.miniaturize(nil)
        }
    }

    func collapseSFTP() {
        guard let session = sftpSession else { return }
        session.isPresented = false
        sftpSession = nil
        if terminalSession == nil && openTabs.isEmpty {
            forceCloseAndDisconnect()
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func removeHostSessions(_ hostID: UUID) {
        let removedTabs = openTabs.filter { $0.server.id == hostID }
        openTabs.removeAll { $0.server.id == hostID }
        for tab in removedTabs {
            tab.isPresented = false
            tab.splitContainer.syncInputFocus(windowIsKey: false)
        }
        if terminalSession?.server.id == hostID {
            terminalSession = openTabs.last
            if let next = terminalSession {
                currentHostID = next.server.id
                next.isPresented = true
            }
        }
        if sftpSession?.server.id == hostID {
            sftpSession?.isPresented = false
            sftpSession = nil
        }
        if openTabs.isEmpty && sftpSession == nil {
            forceCloseAndDisconnect()
        } else {
            syncWorkspaceUI(animated: false)
        }
    }

    func bringToFront() {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        onWindowStateChanged?(true)
        if let terminalSession {
            let focusTarget = terminalSession.splitContainer.displaySession
            window.makeFirstResponder(focusTarget.terminal)
        }
    }

    /// Closes this window while detaching live terminal & SFTP sessions so they continue running in the background.
    func detachAndCloseWindow() {
        isForceClosing = false
        detachOwnedSessions()
        if window.isVisible || window.isMiniaturized {
            window.close()
        } else {
            onDidClose?(self)
            onWindowStateChanged?(false)
        }
    }

    /// Detaches all hosted terminal & SFTP views from this window WITHOUT calling `tab.stop()`.
    /// Sessions remain alive inside `model.terminalSessions` / `airtty-netd` for instant reattach.
    func detachOwnedSessions() {
        guard !hasCleanedUp else { return }
        hasCleanedUp = true
        presentation.finish()
        let detachedTabs = openTabs
        openTabs.removeAll()
        terminalSession = nil
        for tab in detachedTabs {
            tab.isPresented = false
            tab.inputFocused = false
            tab.splitContainer.syncInputFocus(windowIsKey: false)
        }
        if let sftp = sftpSession {
            sftp.isPresented = false
            sftpSession = nil
        }
        model.notifyWorkspaceSessionsChanged()
    }

    /// Closes this standard window immediately and disconnects all terminal sessions owned by it.
    func forceCloseAndDisconnect() {
        isForceClosing = true
        cleanupOwnedSessions()
        if window.isVisible || window.isMiniaturized {
            window.close()
        } else {
            onDidClose?(self)
            onWindowStateChanged?(false)
        }
    }

    func cleanupOwnedSessions() {
        guard !hasCleanedUp else { return }
        hasCleanedUp = true
        presentation.finish()
        let tabsToClose = openTabs
        openTabs.removeAll()
        terminalSession = nil
        for tab in tabsToClose {
            tab.isPresented = false
            tab.inputFocused = false
            tab.stop()
            model.removeIdleDuplicateSessionIfUnused(tab.id)
        }
        if let sftp = sftpSession {
            sftp.isPresented = false
            sftpSession = nil
        }
        model.notifyWorkspaceSessionsChanged()
    }
}
