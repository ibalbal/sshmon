import AppKit
import SSHMonCore

extension TerminalSplitContainer where Pane == SSHTerminalSession {
    /// `id` names the tab and never one of its panes, so the tab keeps it when its
    /// first pane is closed, replaced or restored as a different leaf.
    convenience init(id: TerminalTabID, primarySession primary: SSHTerminalSession) {
        self.init(
            id: id,
            root: primary,
            make: { [weak primary] source, slot in
                primary?.newSplitPane(from: source, on: source.server, slot: slot)
            },
            install: { [weak primary] pane in primary?.wireCompanionSplitSession(pane) },
            launch: { [weak primary] pane, source in
                primary?.startSplitPane(pane, from: source)
            },
            confirmation: primary.closeConfirmation,
            closeTab: { [weak primary] _, _ in primary?.onTabShortcut?(.closeCurrentTab) },
            changed: { [weak primary] in primary?.onLayoutChanged?() }
        )
        primarySession = primary
        ownedPanes.removeValue(forKey: primary.id)
    }

    @discardableResult
    func split(axis: TerminalSplitTree.Axis, from sourceID: TerminalPaneID? = nil,
               server: ServerDefinition?) -> SSHTerminalSession? {
        guard let server else { return split(axis: axis, from: sourceID) }
        return insertSplit(axis: axis, from: sourceID) { source, slot in
            primarySession?.newSplitPane(from: source, on: server, slot: slot)
        }
    }

    var hasCrossServerPanes: Bool {
        Set(panes.map(\.server.id)).count > 1
    }

    var allServerIDs: Set<UUID> {
        Set(panes.map(\.server.id))
    }

    var firstWaitingApprovalPane: SSHTerminalSession? {
        panes.first { $0.tabActivityState == .waitingApproval }
    }

    var anyWaitingApproval: Bool {
        firstWaitingApprovalPane != nil
    }

    var activeConnectionCount: Int {
        panes.filter { !$0.isDemo && ($0.status == .connected || $0.status == .connecting || $0.status == .daemonRestarting) }.count
    }

    var hasActiveConnections: Bool { activeConnectionCount > 0 }
    var ownsInputResponder: Bool { panes.contains { $0.terminal.ownsInputResponder } }
    var anyBellActive: Bool { panes.contains { $0.bellActive } }
    var anyUnreadOutput: Bool { panes.contains { $0.hasUnreadOutput } }
    var anyCompletedUnreadTask: Bool { panes.contains { $0.hasCompletedUnreadTask } }

    func broadcastShellCommand(_ rawCommand: String, execute: Bool = true) {
        let sanitized = String(rawCommand.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\0" })
        guard !sanitized.isEmpty else { return }
        for pane in panes {
            pane.sendSinglePaneShellCommand(sanitized, execute: execute)
        }
    }

    func markAllRead() {
        for pane in panes { pane.markRead() }
        primarySession?.markRead()
    }

    func syncInputFocus(windowIsKey: Bool) {
        for pane in panes {
            let paneFocused = windowIsKey && pane.terminal.ownsInputResponder
            if pane.host.inputFocused != paneFocused {
                pane.host.inputFocused = paneFocused
            }
        }
        if let primarySession {
            let anyFocused = windowIsKey && ownsInputResponder
            if primarySession.host.inputFocused != anyFocused {
                primarySession.host.inputFocused = anyFocused
            }
        }
    }

    func refreshAllPaneDimensions() {
        for pane in panes { pane.refreshDimensions() }
    }

    func refreshAllPaneAppearances(isDark: Bool? = nil) {
        let currentPanes = panes
        for pane in currentPanes {
            pane.refreshAppearance(isDark: isDark)
        }
        if let primarySession, !currentPanes.contains(where: { $0.id == primarySession.id }) {
            primarySession.refreshAppearance(isDark: isDark)
        }
    }

    func stopAllCompanionsAndReset() {
        guard let primarySession else { return }
        let currentCompanions = Array(ownedPanes.values)
        restoreSplitLayout(tree: TerminalSplitTree(leaf: primarySession.id), companions: [])
        for companion in currentCompanions {
            companion.isPresented = false
            companion.host.inputFocused = false
            companion.stopSinglePane()
            companion.owningSplitContainer = nil
        }
    }

    func setPresented(_ presented: Bool) {
        for companion in ownedPanes.values {
            if companion.isPresented != presented {
                companion.isPresented = presented
            }
        }
    }
}

extension SSHTerminalSession: TerminalSplitPane {
    var splitTitle: String { tabServerTitle }

    func closePreviewOrIdlePane() -> Bool {
        if isDemo || core == nil {
            stopSinglePane()
            return true
        }
        if isSharedGuestSession {
            Task { await detachSinglePane() }
            return true
        }
        return false
    }

    func syncSplitFocus(windowIsKey: Bool) { _splitContainer?.syncInputFocus(windowIsKey: windowIsKey) }

    func didLeaveSplit() {
        host.inputFocused = false
        if owningSplitContainer != nil {
            isPresented = false
            owningSplitContainer = nil
        }
    }

    fileprivate func newSplitPane(from source: SSHTerminalSession, on destination: ServerDefinition,
                                  slot: Int) -> SSHTerminalSession {
        let pane = makeCompanionSplitSession(for: destination, paneSlot: slot)
        if destination.id == source.server.id, let directory = source.ownWorkingDirectoryForNewTab {
            pane.queueInitialDirectory(directory)
        }
        return pane
    }

    func startSplitPane(_ companion: SSHTerminalSession, from focused: SSHTerminalSession) {
        let primary = self
        let isSameServer = focused.server.id == companion.server.id
        let shouldAutoStart = focused.hasStarted || primary.hasStarted || !isSameServer
        if shouldAutoStart {
            if companion.isDemo {
                companion.showPreview()
                if let window = focused.terminal.window ?? primary.terminal.window {
                    DispatchQueue.main.async { [weak companion, weak window] in
                        guard let companion, let window else { return }
                        window.contentView?.layoutSubtreeIfNeeded()
                        companion.refreshDimensions()
                        window.makeFirstResponder(companion.terminal)
                    }
                }
            } else if let window = focused.terminal.window ?? primary.terminal.window {
                companion.activate(in: window, focus: true)
            } else {
                companion.start(focusOnConnect: true)
            }
        }
    }
}
