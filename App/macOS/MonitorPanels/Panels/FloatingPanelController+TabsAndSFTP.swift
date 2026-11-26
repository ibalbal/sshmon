import AppKit
import Foundation
import SSHMonCore

extension FloatingPanelController {
    // MARK: - Terminal Tabs & SFTP Expansion

    func syncTabs(_ sessions: [SSHTerminalSession], active: SSHTerminalSession) {
        for item in sessions where !openTabs.contains(where: { $0 === item }) {
            openTabs.append(item)
        }
        if !openTabs.contains(where: { $0 === active }) {
            openTabs.append(active)
        }
        terminalSession?.isPresented = false
        terminalSession = active
        active.isPresented = true
    }

    func toggleTerminal(_ session: SSHTerminalSession, initialTabs: [SSHTerminalSession] = []) {
        if terminalSession != nil { collapseTerminal(); return }
        openTabs = initialTabs.isEmpty ? [session] : initialTabs
        if !openTabs.contains(where: { $0 === session }) {
            openTabs.append(session)
        }
        terminalSession = session
        session.isPresented = true
        renderContent()
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyPreferences(animated: true)
        panel.makeKeyAndOrderFront(nil)
        session.activate(in: panel, focus: true)
    }

    func toggleSFTP(_ explicitSession: SSHSFTPSession? = nil) {
        if sftpSession != nil { collapseSFTP(); return }
        let activeHostID = terminalSession?.server.id ?? model.server.id
        let activeServer = terminalSession?.server ?? model.server
        let resolved = explicitSession
            ?? sftpSessionProvider?(activeHostID)
            ?? SSHSFTPSession(
                server: activeServer,
                isDemo: model.isDemo,
                presenter: AuthenticationPresenter()
            )
        sftpSession = resolved
        resolved.isPresented = true
        renderContent()
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyPreferences(animated: true)
        panel.makeKeyAndOrderFront(nil)
        resolved.activate()
    }

    func presentSFTP(_ session: SSHSFTPSession, animated: Bool = true) {
        sftpSession?.isPresented = false
        sftpSession = session
        session.isPresented = true
        renderContent()
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyPreferences(animated: animated)
        panel.makeKeyAndOrderFront(nil)
        session.activate()
    }

    func collapseSFTP() {
        guard let session = sftpSession else { return }
        session.isPresented = false
        sftpSession = nil
        if terminalSession == nil {
            monitorCollapsed = false
        }
        applyPreferences(animated: true)
        onSFTPCollapsed?()
    }

    func toggleMonitorCollapsed() {
        guard isWorkspaceExpanded else { return }
        monitorCollapsed.toggle()
        applyPreferences(animated: true)
    }

    func selectTab(_ tabID: UUID) {
        guard let target = openTabs.first(where: { $0.id == tabID }) else { return }
        terminalSession?.isPresented = false
        terminalSession?.inputFocused = false
        terminalSession = target
        target.isPresented = true
        if sftpSession != nil, sftpSession?.server.id != target.server.id,
           let switchedSFTP = sftpSessionProvider?(target.server.id) {
            sftpSession?.isPresented = false
            sftpSession = switchedSFTP
            switchedSFTP.isPresented = true
            switchedSFTP.activate()
        }
        activateTabProvider?(target.id)
        applyPreferences(animated: false)
        target.activate(in: panel, focus: true)
    }

    func hasOpenTab(_ tabID: UUID) -> Bool {
        openTabs.contains(where: { $0.id == tabID }) || terminalSession?.id == tabID
    }

    func addSameServerTab(initialDirectory: String? = nil) {
        let hostID = terminalSession?.server.id ?? model.server.id
        let created = createAdditionalTabProvider?(hostID)
            ?? SSHTerminalSession(
                instanceNumber: openTabs.filter { $0.server.id == hostID }.count + 1,
                server: terminalSession?.server ?? model.server,
                isDemo: model.isDemo,
                presenter: AuthenticationPresenter()
            )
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
        let hostID = sourceTab?.server.id ?? model.server.id
        let server = sourceTab?.server ?? model.server
        let created = createAdditionalTabProvider?(hostID)
            ?? SSHTerminalSession(
                instanceNumber: openTabs.filter { $0.server.id == hostID }.count + 1,
                server: server,
                isDemo: model.isDemo,
                presenter: AuthenticationPresenter()
            )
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
        if let existing = openTabs.first(where: { $0.server.id == serverID }) {
            selectTab(existing.id)
            return
        }
        guard let target = openServerTabProvider?(serverID) else { return }
        openTabs.append(target)
        selectTab(target.id)
    }

    func closeTab(_ tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let removed = openTabs.remove(at: idx)
        removed.isPresented = false
        removed.inputFocused = false
        removed.stop()
        removeUnusedTabProvider?(tabID)
        if openTabs.isEmpty {
            terminalSession = nil
            if sftpSession == nil {
                monitorCollapsed = false
            }
            panel.makeFirstResponder(nil)
            applyPreferences(animated: true)
            onTerminalCollapsed?()
            return
        }
        if terminalSession?.id == tabID {
            let next = openTabs[min(max(0, idx - 1), openTabs.count - 1)]
            selectTab(next.id)
        } else {
            applyPreferences(animated: false)
        }
    }

    func collapseTerminal() {
        guard let session = terminalSession else { return }
        panel.makeFirstResponder(nil)
        session.isPresented = false; session.inputFocused = false
        for tab in openTabs { tab.isPresented = false; tab.inputFocused = false }
        openTabs.removeAll()
        terminalSession = nil
        if sftpSession == nil {
            monitorCollapsed = false
        }
        applyPreferences(animated: true)
        onTerminalCollapsed?()
    }
}
