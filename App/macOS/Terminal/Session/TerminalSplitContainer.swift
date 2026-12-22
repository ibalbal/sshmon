import AppKit
import Foundation
import Observation
import SSHMonCore

/// Manages a recursive binary tree of split terminal panes inside a single workspace tab,
/// supporting both same-server and cross-server split panes plus `⌥⌘I` Broadcast Input.
@MainActor
@Observable
final class TerminalSplitContainer {
    @ObservationIgnored private weak var primarySession: SSHTerminalSession?
    @ObservationIgnored let primarySessionID: UUID
    private var ownedCompanions: [UUID: SSHTerminalSession] = [:]
    private var tree: TerminalSplitTree
    private(set) var isBroadcastInputEnabled = false

    init(primarySession: SSHTerminalSession) {
        self.primarySession = primarySession
        self.primarySessionID = primarySession.id
        self.tree = TerminalSplitTree(leaf: primarySession.id)
    }

    func restoreSplitLayout(tree restoredTree: TerminalSplitTree, companions: [SSHTerminalSession]) {
        ownedCompanions.removeAll()
        for companion in companions where companion.id != primarySessionID {
            ownedCompanions[companion.id] = companion
            primarySession?.wireCompanionSplitSession(companion)
        }
        tree = restoredTree
        syncFocusFlags()
    }

    var splitTree: TerminalSplitTree { tree }
    var rootNode: TerminalSplitTree.Node? { tree.root }
    var leafIDs: [UUID] { tree.leaves }
    var focusedSessionID: UUID { tree.focused ?? tree.leaves.first ?? primarySessionID }
    var paneCount: Int { tree.leaves.count }
    var hasSplits: Bool { tree.leaves.count > 1 }
    var canSplit: Bool { tree.leaves.count < TerminalSplitTree.maxLeaves }

    var panes: [SSHTerminalSession] {
        tree.leaves.compactMap { session(for: $0) }
    }

    var companions: [SSHTerminalSession] {
        Array(ownedCompanions.values)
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

    func contains(_ sessionID: UUID) -> Bool {
        tree.leaves.contains(sessionID) && session(for: sessionID) != nil
    }

    func session(for id: UUID) -> SSHTerminalSession? {
        if id == primarySessionID { return primarySession }
        return ownedCompanions[id]
    }

    var focusedSession: SSHTerminalSession? {
        if let focusedID = tree.focused,
           tree.leaves.contains(focusedID),
           let current = session(for: focusedID) {
            return current
        }
        return panes.first ?? primarySession
    }

    func activeSession(fallback: SSHTerminalSession) -> SSHTerminalSession {
        focusedSession ?? fallback
    }

    var displaySession: SSHTerminalSession {
        if let resolved = focusedSession ?? ownedCompanions.values.first ?? primarySession {
            return resolved
        }
        preconditionFailure("TerminalSplitContainer has no live sessions")
    }

    var activeConnectionCount: Int {
        panes.filter { !$0.isDemo && ($0.status == .connected || $0.status == .connecting || $0.status == .daemonRestarting) }.count
    }

    var hasActiveConnections: Bool { activeConnectionCount > 0 }
    var ownsInputResponder: Bool { panes.contains { $0.terminal.ownsInputResponder } }
    var anyBellActive: Bool { panes.contains { $0.bellActive } }
    var anyUnreadOutput: Bool { panes.contains { $0.hasUnreadOutput } }
    var anyCompletedUnreadTask: Bool { panes.contains { $0.hasCompletedUnreadTask } }

    func setBroadcastInputEnabled(_ enabled: Bool) {
        let effective = enabled && hasSplits
        if isBroadcastInputEnabled != effective {
            isBroadcastInputEnabled = effective
        }
    }

    func toggleBroadcastInput() {
        guard hasSplits else {
            if isBroadcastInputEnabled { isBroadcastInputEnabled = false }
            return
        }
        isBroadcastInputEnabled.toggle()
    }

    /// Pure deterministic sibling lookup for `SSHShellView.broadcastTargetsProvider`.
    func broadcastSiblingShells(excluding sourceSessionID: UUID) -> [SSHShellView] {
        guard isBroadcastInputEnabled, hasSplits else { return [] }
        return panes.compactMap { pane in
            pane.id == sourceSessionID ? nil : pane.terminal
        }
    }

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

    func reconnectDisconnectedPanes() {
        let target = displaySession
        guard target.reconnectAction == .start else { return }
        target.reconnect()
        for pane in panes where pane.id != target.id && pane.reconnectAction == .start {
            pane.reconnect(focusOnConnect: false)
        }
    }

    func syncInputFocus(windowIsKey: Bool) {
        for pane in panes {
            let paneFocused = windowIsKey && pane.terminal.ownsInputResponder
            if pane.inputFocused != paneFocused {
                pane.inputFocused = paneFocused
            }
        }
        if let primarySession {
            let anyFocused = windowIsKey && ownsInputResponder
            if primarySession.inputFocused != anyFocused {
                primarySession.inputFocused = anyFocused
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

    @discardableResult
    func split(
        axis: TerminalSplitTree.Axis,
        from sourceSessionID: UUID? = nil,
        server targetServer: ServerDefinition? = nil
    ) -> SSHTerminalSession? {
        guard canSplit, let primary = primarySession else { return nil }
        let targetID: UUID
        if let sourceSessionID {
            guard contains(sourceSessionID) else { return nil }
            targetID = sourceSessionID
        } else if let focusedID = tree.focused, contains(focusedID) {
            targetID = focusedID
        } else if let firstID = tree.leaves.first, contains(firstID) {
            targetID = firstID
        } else {
            return nil
        }
        guard let focused = session(for: targetID) else { return nil }

        let resolvedServer = targetServer ?? focused.server
        let isSameServer = (resolvedServer.id == focused.server.id)
        let inheritedCWD = isSameServer ? focused.ownWorkingDirectoryForNewTab : nil
        let nextPaneOrdinal = ownedCompanions.count + 1
        let companion = primary.makeCompanionSplitSession(
            for: resolvedServer,
            paneSlot: nextPaneOrdinal
        )
        guard companion.id != primarySessionID, ownedCompanions[companion.id] == nil else {
            return nil
        }

        let previousCount = tree.leaves.count
        var updatedTree = tree
        updatedTree.split(targetID, axis: axis, inserting: companion.id)
        guard updatedTree.leaves.count == previousCount + 1,
              updatedTree.leaves.contains(companion.id) else {
            return nil
        }
        tree = updatedTree

        if isSameServer, let inheritedCWD, !inheritedCWD.isEmpty {
            companion.queueInitialDirectory(inheritedCWD)
        }
        ownedCompanions[companion.id] = companion
        primary.wireCompanionSplitSession(companion)
        syncFocusFlags()
        primary.onLayoutChanged?()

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
        return companion
    }

    func focus(_ sessionID: UUID, makeFirstResponder: Bool = true) {
        guard contains(sessionID) else { return }
        if tree.focused != sessionID {
            tree.focus(sessionID)
        }
        if let target = session(for: sessionID) {
            target.markRead()
            if target.isAwaitingDeferredAttach {
                target.attachIfDeferred()
            }
            syncFocusFlags()
            if makeFirstResponder {
                target.terminal.requestFocusWhenAttached()
            }
        }
    }

    func focusNextPane() {
        let ordered = panes
        guard ordered.count > 1 else { return }
        let currentIdx = ordered.firstIndex(where: { $0.id == focusedSessionID }) ?? 0
        focus(ordered[(currentIdx + 1) % ordered.count].id, makeFirstResponder: true)
    }

    func focusPreviousPane() {
        let ordered = panes
        guard ordered.count > 1 else { return }
        let currentIdx = ordered.firstIndex(where: { $0.id == focusedSessionID }) ?? 0
        focus(ordered[(currentIdx - 1 + ordered.count) % ordered.count].id, makeFirstResponder: true)
    }

    func neighbor(
        of sessionID: UUID? = nil,
        direction: TerminalSplitTree.Direction
    ) -> UUID? {
        guard let sourceID = sessionID ?? tree.focused ?? tree.leaves.first else { return nil }
        return tree.neighbor(of: sourceID, direction)
    }

    func updateRatio(splitID: UUID, ratio: Double) {
        var updatedTree = tree
        updatedTree.setRatio(ratio, split: splitID)
        guard updatedTree.root != tree.root else { return }
        tree = updatedTree
        for pane in panes { pane.refreshDimensions() }
        primarySession?.onLayoutChanged?()
    }

    func resetRatio(splitID: UUID) {
        updateRatio(splitID: splitID, ratio: 0.5)
    }

    /// Unified entry point for menu / toolbar / router split-pane close requests.
    func requestClosePane(_ sessionID: UUID? = nil, in preferredWindow: NSWindow? = nil) {
        let targetID = sessionID ?? focusedSessionID
        primarySession?.requestCloseSplitPane(targetID, in: preferredWindow)
    }

    /// Confirms and closes a live split pane strictly using a `MacConfirmedTermination` token
    /// produced by `MacTerminalCloseConfirmation` (`P2-0506-confirm-target`, §13.8.2):
    /// removes the pane from the split tree ONLY when `terminateAndForget` settles `.forgotten`.
    @discardableResult
    func closePaneConfirmed(
        _ sessionID: UUID? = nil,
        confirmation: MacConfirmedTermination
    ) async -> TerminalForgetOutcome {
        let targetID = sessionID ?? focusedSessionID
        guard hasSplits, tree.leaves.contains(targetID), let target = session(for: targetID) else {
            return .forgotten
        }
        let outcome = await target.terminateAndForget(confirmed: confirmation)
        guard outcome == .forgotten else {
            return outcome
        }
        removeSettledPane(targetID)
        return .forgotten
    }

    /// Closes an already-ended or history-only split pane without ever terminating a host process.
    @discardableResult
    func closeUnattachedPane(_ sessionID: UUID? = nil) async -> TerminalForgetOutcome {
        let targetID = sessionID ?? focusedSessionID
        guard hasSplits, tree.leaves.contains(targetID), let target = session(for: targetID) else {
            return .forgotten
        }
        let outcome = await target.closeUnattachedPane()
        guard outcome == .forgotten else {
            return outcome
        }
        removeSettledPane(targetID)
        return .forgotten
    }

    /// Synchronously removes a Demo or never-started (`core == nil`) split pane using `detach` only.
    /// Live panes with a `TerminalSessionCore` are rejected here.
    @discardableResult
    func removeUnstartedOrDemoPane(_ sessionID: UUID) -> Bool {
        guard hasSplits, tree.leaves.contains(sessionID), let target = session(for: sessionID) else {
            return false
        }
        guard target.isDemo || target.core == nil else {
            return false
        }
        target.stopSinglePane()
        removeSettledPane(sessionID)
        return true
    }

    /// Removes a split pane whose checkpoint forget has already settled `.forgotten` (e.g. after retry).
    func removeForgottenPane(_ sessionID: UUID) {
        guard hasSplits, tree.leaves.contains(sessionID), let target = session(for: sessionID) else {
            return
        }
        guard target.currentAttachmentIdentity == nil else { return }
        removeSettledPane(sessionID)
    }

    private func removeSettledPane(_ targetID: UUID) {
        let hostWindow = session(for: targetID)?.terminal.window ?? primarySession?.terminal.window
        tree.remove(targetID)
        if !hasSplits && isBroadcastInputEnabled {
            isBroadcastInputEnabled = false
        }
        if let removedCompanion = ownedCompanions.removeValue(forKey: targetID) {
            removedCompanion.isPresented = false
            removedCompanion.inputFocused = false
            removedCompanion.owningSplitContainer = nil
        } else if targetID == primarySessionID, let primary = primarySession {
            primary.inputFocused = false
        }
        syncFocusFlags()
        primarySession?.onLayoutChanged?()
        if let nextSession = focusedSession {
            nextSession.markRead()
            if let window = nextSession.terminal.window ?? hostWindow {
                DispatchQueue.main.async { [weak nextSession, weak window] in
                    guard let nextSession, let window else { return }
                    window.contentView?.layoutSubtreeIfNeeded()
                    nextSession.refreshDimensions()
                    window.makeFirstResponder(nextSession.terminal)
                }
            }
        }
        for pane in panes { pane.refreshDimensions() }
    }

    func stopAllCompanionsAndReset() {
        let currentCompanions = Array(ownedCompanions.values)
        ownedCompanions.removeAll()
        tree = TerminalSplitTree(leaf: primarySessionID)
        isBroadcastInputEnabled = false
        for companion in currentCompanions {
            companion.isPresented = false
            companion.inputFocused = false
            companion.stopSinglePane()
            companion.owningSplitContainer = nil
        }
    }

    func setPresented(_ presented: Bool) {
        for companion in ownedCompanions.values {
            if companion.isPresented != presented {
                companion.isPresented = presented
            }
        }
    }

    func syncFocusFlags() {
        let hostWindow = panes.compactMap { $0.terminal.window }.first ?? primarySession?.terminal.window
        syncInputFocus(windowIsKey: hostWindow?.isKeyWindow ?? false)
    }
}
