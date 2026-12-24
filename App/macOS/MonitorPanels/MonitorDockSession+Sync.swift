import Foundation
import SSHMonCore

extension MonitorDockSession {
    func resolvedVisibleTabs() -> [SSHTerminalSession] {
        var seen = Set<TerminalTabID>()
        var result: [SSHTerminalSession] = []
        for tabID in visibleTerminalTabIDs where seen.insert(tabID).inserted {
            if let tab = model.session(byTabID: tabID), ids.contains(tab.server.id) {
                result.append(tab)
            }
        }
        if visibleTerminalTabIDs.count != result.count {
            visibleTerminalTabIDs = result.map(\.tabID)
        }
        return result
    }

    func ensureHostTabsVisible(_ id: UUID, preferredTabID: TerminalTabID? = nil) {
        guard ids.contains(id) else { return }
        var hostSessions = model.standaloneSessions(for: id)
        if hostSessions.isEmpty, let created = model.prepareSharedTerminal(for: id) {
            hostSessions = [created]
        }
        let alreadyHasVisibleTabForHost = visibleTerminalTabIDs.contains {
            model.session(byTabID: $0)?.server.id == id
        }
        if !alreadyHasVisibleTabForHost {
            for session in hostSessions where !visibleTerminalTabIDs.contains(session.tabID) {
                visibleTerminalTabIDs.append(session.tabID)
            }
        }
        if let preferred = preferredTabID,
           hostSessions.contains(where: { $0.tabID == preferred }) {
            activeTerminalTabID = preferred
            model.setActiveTerminalTab(preferred)
        } else if let current = activeTerminalTabID,
                  hostSessions.contains(where: { $0.tabID == current }) {
            model.setActiveTerminalTab(current)
        } else if let active = model.existingTerminalSession(for: id) ?? hostSessions.last {
            activeTerminalTabID = active.tabID
            model.setActiveTerminalTab(active.tabID)
        }
    }

    func toggleMonitorCollapsed() {
        guard workspaceExpanded else { return }
        monitorCollapsed.toggle()
    }

    func addSameServerTerminalTab(initialDirectory: String? = nil) {
        guard let id = previewID, ids.contains(id),
              let created = model.createAdditionalTerminalSession(for: id) else { return }
        if let initialDirectory, !initialDirectory.isEmpty {
            created.queueInitialDirectory(initialDirectory)
        }
        if let lastSameHostIdx = visibleTerminalTabIDs.lastIndex(where: { model.session(byTabID: $0)?.server.id == id }) {
            visibleTerminalTabIDs.insert(created.tabID, at: lastSameHostIdx + 1)
        } else {
            visibleTerminalTabIDs.append(created.tabID)
        }
        activeTerminalTabID = created.tabID
        model.setActiveTerminalTab(created.tabID)
        terminalOpenHostIDs.insert(id)
        interaction.choose(id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        publish()
        changedWorkspace?()
        activateTerminal?()
    }

    func openTabInCurrentDirectory(from sourceTabID: TerminalTabID) {
        guard let sourceTab = model.session(byTabID: sourceTabID),
              ids.contains(sourceTab.server.id),
              let created = model.createAdditionalTerminalSession(for: sourceTab.server.id) else { return }
        if let dir = sourceTab.currentWorkingDirectoryForNewTab {
            created.queueInitialDirectory(dir)
        }
        let hostID = sourceTab.server.id
        if let sourceIdx = visibleTerminalTabIDs.firstIndex(of: sourceTabID) {
            visibleTerminalTabIDs.insert(created.tabID, at: sourceIdx + 1)
        } else if let lastSameHostIdx = visibleTerminalTabIDs.lastIndex(where: { model.session(byTabID: $0)?.server.id == hostID }) {
            visibleTerminalTabIDs.insert(created.tabID, at: lastSameHostIdx + 1)
        } else {
            visibleTerminalTabIDs.append(created.tabID)
        }
        let previousHost = previewID
        activeTerminalTabID = created.tabID
        model.setActiveTerminalTab(created.tabID)
        terminalOpenHostIDs.insert(hostID)
        interaction.choose(hostID, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(hostID), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = hostID }
        if previousHost == hostID {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func openServerTerminalTab(_ serverID: UUID) {
        guard ids.contains(serverID) else { return }
        let existingVisibleForHost = resolvedVisibleTabs().filter { $0.server.id == serverID }
        if let target = existingVisibleForHost.first(where: { $0.tabID == model.existingTerminalSession(for: serverID)?.tabID })
            ?? existingVisibleForHost.last {
            selectTerminalTab(target.tabID)
        } else {
            openTerminal(serverID)
        }
    }

    func selectTerminalTab(_ tabID: TerminalTabID) {
        guard let tab = model.session(byTabID: tabID), ids.contains(tab.server.id) else { return }
        if !visibleTerminalTabIDs.contains(tabID) {
            visibleTerminalTabIDs.append(tabID)
        }
        let previousHost = previewID
        activeTerminalTabID = tabID
        model.setActiveTerminalTab(tabID)
        terminalOpenHostIDs.insert(tab.server.id)
        interaction.choose(tab.server.id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(tab.server.id), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = tab.server.id }
        if previousHost == tab.server.id {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func closeTerminalTab(_ tabID: TerminalTabID) {
        let currentIndex = visibleTerminalTabIDs.firstIndex(of: tabID)
        let closedHostID = model.session(byTabID: tabID)?.server.id
        visibleTerminalTabIDs.removeAll { $0 == tabID }
        model.removeIdleDuplicateSessionIfUnused(tabID)
        let remaining = resolvedVisibleTabs()
        if let closedHostID, !remaining.contains(where: { $0.server.id == closedHostID }) {
            terminalOpenHostIDs.remove(closedHostID)
        }
        guard !remaining.isEmpty else {
            activeTerminalTabID = nil
            if !sftpExpanded {
                monitorCollapsed = false
            }
            interaction.setTerminalExpanded(false, now: now)
            publish()
            return
        }
        let nextTab: SSHTerminalSession
        if let currentActive = activeTerminalTabID,
           let stillActive = remaining.first(where: { $0.tabID == currentActive }) {
            nextTab = stillActive
        } else if let idx = currentIndex {
            let clamped = min(max(0, idx - 1), remaining.count - 1)
            nextTab = remaining[clamped]
        } else {
            nextTab = remaining[remaining.count - 1]
        }
        let previousHost = previewID
        activeTerminalTabID = nextTab.tabID
        model.setActiveTerminalTab(nextTab.tabID)
        terminalOpenHostIDs.insert(nextTab.server.id)
        interaction.choose(nextTab.server.id, hold: true, now: now)
        interaction.setTerminalExpanded(true, now: now)
        interaction.setSFTPExpanded(sftpOpenHostIDs.contains(nextTab.server.id), now: now)
        publish()
        model.updateDockPreferences { $0.selectedHostID = nextTab.server.id }
        if previousHost == nextTab.server.id {
            changedWorkspace?()
        }
        activateTerminal?()
    }

    func closeTerminalPane() {
        visibleTerminalTabIDs.removeAll()
        activeTerminalTabID = nil
        terminalOpenHostIDs.removeAll()
        if !sftpExpanded {
            monitorCollapsed = false
        }
        interaction.setTerminalExpanded(false, now: now)
        publish()
    }

    func setTerminalExpanded(_ value: Bool) {
        if let id = previewID {
            if value {
                terminalOpenHostIDs.insert(id)
                ensureHostTabsVisible(id)
            } else {
                terminalOpenHostIDs.remove(id)
                visibleTerminalTabIDs.removeAll { model.session(byTabID: $0)?.server.id == id }
                if !sftpExpanded { monitorCollapsed = false }
            }
        } else if !value && !sftpExpanded {
            monitorCollapsed = false
        }
        interaction.setTerminalExpanded(value, now: now); publish()
    }

    func openTerminal(_ id: UUID, inNewWindow: Bool = false) {
        guard ids.contains(id) else { return }
        dismiss()
        model.updateDockPreferences { $0.selectedHostID = id }
        _ = model.workbenchRouter.openTerminal(for: id, inNewWindow: inNewWindow, focus: true)
    }

    func closeTerminal(for id: UUID? = nil) {
        guard let target = id else {
            closeTerminalPane()
            return
        }
        terminalOpenHostIDs.remove(target)
        visibleTerminalTabIDs.removeAll { model.session(byTabID: $0)?.server.id == target }
        if previewID == target {
            if !sftpExpanded { monitorCollapsed = false }
            interaction.setTerminalExpanded(false, now: now)
            publish()
        } else {
            changedWorkspace?()
        }
    }

    // MARK: - SFTP Expansion Controls

    func setSFTPExpanded(_ value: Bool) {
        if let id = previewID {
            if value {
                sftpOpenHostIDs.insert(id)
            } else {
                sftpOpenHostIDs.remove(id)
                if !terminalExpanded { monitorCollapsed = false }
            }
        } else if !value && !terminalExpanded {
            monitorCollapsed = false
        }
        interaction.setSFTPExpanded(value, now: now)
        publish()
        if value {
            activateSFTP?()
        }
    }

    func openSFTP(_ id: UUID, inNewWindow: Bool = false) {
        guard ids.contains(id) else { return }
        dismiss()
        model.updateDockPreferences { $0.selectedHostID = id }
        _ = model.workbenchRouter.openSFTP(for: id, inNewWindow: inNewWindow, focus: true)
    }

    func closeSFTPPane() {
        if let id = previewID {
            sftpOpenHostIDs.remove(id)
        }
        if !terminalExpanded {
            monitorCollapsed = false
        }
        interaction.setSFTPExpanded(false, now: now)
        publish()
    }

    func closeSFTP(for id: UUID? = nil) {
        guard let target = id else {
            closeSFTPPane()
            return
        }
        sftpOpenHostIDs.remove(target)
        if previewID == target {
            if !terminalExpanded { monitorCollapsed = false }
            interaction.setSFTPExpanded(false, now: now)
            publish()
        } else {
            changedWorkspace?()
        }
    }

    func toggleSFTP() {
        setSFTPExpanded(!sftpExpanded)
    }
}
