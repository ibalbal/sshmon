import AppKit
import Foundation
import Observation
import SSHMonCore

@MainActor
protocol TerminalSplitPane: AnyObject {
    var id: UUID { get }
    var terminal: SSHShellView { get }
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { get }
    var isAwaitingDeferredAttach: Bool { get }
    func attachIfDeferred()
    func markRead()
    func refreshDimensions()
    var splitTitle: String { get }
    func terminateAndForget(confirmed: MacConfirmedTermination) async -> TerminalForgetOutcome
    func closeUnattachedPane() async -> TerminalForgetOutcome
    func closePreviewOrIdlePane() -> Bool
    func didLeaveSplit()
    func syncSplitFocus(windowIsKey: Bool)
}

@MainActor
protocol TerminalSplitCommands: AnyObject {
    var canSplit: Bool { get }
    var hasSplits: Bool { get }
    func splitFocused(_ axis: TerminalSplitTree.Axis)
    func focusNextPane()
    func focusPreviousPane()
    func requestClosePane(_ sessionID: UUID?, in window: NSWindow?)
}

/// One tab, one layout. Workbench owns local tabs directly. An SSH tab is retained by
/// its original session, so only that anchor must be weak to avoid a cycle.
@MainActor
@Observable
final class TerminalSplitContainer<Pane: TerminalSplitPane>: TerminalSplitCommands {
    @ObservationIgnored weak var primarySession: Pane?
    let primarySessionID: UUID
    var ownedPanes: [UUID: Pane]
    private var tree: TerminalSplitTree
    var isBroadcastInputEnabled = false
    private let make: (Pane, Int) -> Pane?
    private let install: (Pane) -> Void
    private let launch: (Pane, Pane) -> Void
    private let confirmation: MacTerminalCloseConfirmation
    private let closeTab: (UUID, NSWindow?) -> Void
    private let changed: () -> Void

    init(root: Pane, make: @escaping (Pane, Int) -> Pane?,
         install: @escaping (Pane) -> Void, launch: @escaping (Pane, Pane) -> Void,
         confirmation: MacTerminalCloseConfirmation,
         closeTab: @escaping (UUID, NSWindow?) -> Void, changed: @escaping () -> Void) {
        primarySessionID = root.id
        ownedPanes = [root.id: root]
        tree = TerminalSplitTree(leaf: root.id)
        self.make = make
        self.install = install
        self.launch = launch
        self.confirmation = confirmation
        self.closeTab = closeTab
        self.changed = changed
        bind(root)
    }

    private func bind(_ pane: Pane) {
        let shell = pane.terminal
        let id = pane.id
        shell.didBecomeFirstResponder = { [weak self] in self?.focus(id, makeFirstResponder: false) }
        shell.splitRightRequested = { [weak self] in _ = self?.split(axis: .horizontal, from: id) }
        shell.splitDownRequested = { [weak self] in _ = self?.split(axis: .vertical, from: id) }
        shell.closeSplitPaneRequested = { [weak self] in self?.requestClosePane(id) }
        shell.closeTabRequested = shell.closeSplitPaneRequested
        shell.focusNextPaneRequested = { [weak self] in self?.focusNextPane() }
        shell.focusPreviousPaneRequested = { [weak self] in self?.focusPreviousPane() }
        shell.canSplitProvider = { [weak self] in self?.canSplit == true }
        shell.hasSplitsProvider = { [weak self] in self?.hasSplits == true }
    }

    func resetToPrimary() {
        ownedPanes = ownedPanes.filter { $0.key == primarySessionID }
        tree = TerminalSplitTree(leaf: primarySessionID)
        isBroadcastInputEnabled = false
    }

    func restoreSplitLayout(tree restoredTree: TerminalSplitTree, companions: [Pane]) {
        resetToPrimary()
        for companion in companions where companion.id != primarySessionID {
            ownedPanes[companion.id] = companion
            bind(companion)
            install(companion)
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

    var panes: [Pane] {
        tree.leaves.compactMap { session(for: $0) }
    }

    var companions: [Pane] {
        panes.filter { $0.id != primarySessionID }
    }

    func contains(_ sessionID: UUID) -> Bool {
        tree.leaves.contains(sessionID) && session(for: sessionID) != nil
    }

    func session(for id: UUID) -> Pane? {
        if id == primarySessionID, let primarySession { return primarySession }
        return ownedPanes[id]
    }

    var focusedSession: Pane? {
        if let focusedID = tree.focused,
           tree.leaves.contains(focusedID),
           let current = session(for: focusedID) {
            return current
        }
        return panes.first ?? primarySession
    }

    var displaySession: Pane {
        guard let focusedSession else {
            preconditionFailure("TerminalSplitContainer has no live sessions")
        }
        return focusedSession
    }

    @discardableResult
    func split(axis: TerminalSplitTree.Axis, from sourceSessionID: UUID? = nil) -> Pane? {
        insertSplit(axis: axis, from: sourceSessionID, make: make)
    }

    func insertSplit(axis: TerminalSplitTree.Axis, from sourceSessionID: UUID?,
                     make: (Pane, Int) -> Pane?) -> Pane? {
        let targetID = sourceSessionID ?? focusedSessionID
        guard canSplit, contains(targetID), let focused = session(for: targetID),
              let companion = make(focused, paneCount),
              companion.id != primarySessionID, ownedPanes[companion.id] == nil else { return nil }

        let previousCount = tree.leaves.count
        var updatedTree = tree
        updatedTree.split(targetID, axis: axis, inserting: companion.id)
        guard updatedTree.leaves.count == previousCount + 1,
              updatedTree.leaves.contains(companion.id) else {
            return nil
        }
        ownedPanes[companion.id] = companion
        tree = updatedTree
        bind(companion)
        install(companion)
        syncFocusFlags()
        launch(companion, focused)
        changed()
        return companion
    }

    func splitFocused(_ axis: TerminalSplitTree.Axis) { split(axis: axis) }

    func focus(_ sessionID: UUID, makeFirstResponder: Bool = true) {
        guard contains(sessionID) else { return }
        if tree.focused != sessionID {
            tree.focus(sessionID)
            changed()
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
        changed()
    }

    func resetRatio(splitID: UUID) {
        updateRatio(splitID: splitID, ratio: 0.5)
    }

    /// Unified entry point for menu / toolbar / router split-pane close requests.
    func requestClosePane(_ sessionID: UUID? = nil, in preferredWindow: NSWindow? = nil) {
        let targetID = sessionID ?? focusedSessionID
        guard contains(targetID), let target = session(for: targetID) else { return }
        guard hasSplits else {
            closeTab(targetID, preferredWindow)
            return
        }
        if target.closePreviewOrIdlePane() {
            removeSettledPane(targetID)
        } else if let identity = target.currentAttachmentIdentity {
            confirmation.confirmCloseSplitPane(
                title: target.splitTitle, paneID: targetID, identity: identity,
                in: preferredWindow ?? target.terminal.window ?? primarySession?.terminal.window
            ) { [weak self, weak target] token in
                Task { @MainActor in
                    guard let self, let target, self.contains(targetID), self.session(for: targetID) === target else { return }
                    if await target.terminateAndForget(confirmed: token) == .forgotten {
                        self.removeSettledPane(targetID)
                    }
                }
            }
        } else {
            Task { @MainActor [weak self, weak target] in
                guard let self, let target, self.contains(targetID), self.session(for: targetID) === target else { return }
                if await target.closeUnattachedPane() == .forgotten {
                    self.removeSettledPane(targetID)
                }
            }
        }
    }

    /// Removes a split pane whose checkpoint forget has already settled `.forgotten` (e.g. after retry).
    func removeForgottenPane(_ sessionID: UUID) {
        guard hasSplits, tree.leaves.contains(sessionID), let target = session(for: sessionID) else {
            return
        }
        guard target.currentAttachmentIdentity == nil else { return }
        removeSettledPane(sessionID)
    }

    func removeSettledPane(_ targetID: UUID) {
        guard hasSplits, contains(targetID), let target = session(for: targetID) else { return }
        tree.remove(targetID)
        if !hasSplits { isBroadcastInputEnabled = false }
        ownedPanes.removeValue(forKey: targetID)
        target.didLeaveSplit()
        syncFocusFlags()
        changed()
        focus(focusedSessionID)
        for pane in panes { pane.refreshDimensions() }
    }

    func syncFocusFlags() {
        let hostWindow = panes.compactMap { $0.terminal.window }.first ?? primarySession?.terminal.window
        (primarySession ?? focusedSession)?.syncSplitFocus(windowIsKey: hostWindow?.isKeyWindow == true)
    }
}
