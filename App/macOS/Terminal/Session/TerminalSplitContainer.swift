import AppKit
import Foundation
import Observation
import SSHMonCore

@MainActor
protocol TerminalSplitPane: AnyObject {
    var id: TerminalPaneID { get }
    var terminal: SSHShellView { get }
    var host: MacTerminalHostBinding { get }
    var core: TerminalSessionCore? { get }
    /// Set only by the tab holding the pane (`TerminalSplitContainer.bind`).
    var onCommandFinished: (@MainActor (TerminalCommandCompletion) -> Void)? { get set }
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
    func requestClosePane(_ sessionID: TerminalPaneID?, in window: NSWindow?)
}

/// A command that finished in one of a tab's panes, named by the tab that holds it.
struct TerminalTabCommandCompletion {
    let tabID: TerminalTabID
    let core: TerminalSessionCore
    let completion: TerminalCommandCompletion
}

/// One tab, one layout. `id` is the tab's own identity: it never names a pane, so
/// replacing any leaf (including the first one) leaves the tab, its registry key and
/// its persisted record unaffected. Workbench owns local tabs directly. An SSH tab is
/// retained by its original session, so only that anchor must be weak to avoid a cycle.
@MainActor
@Observable
final class TerminalSplitContainer<Pane: TerminalSplitPane>: TerminalSplitCommands {
    @ObservationIgnored weak var primarySession: Pane?
    let id: TerminalTabID
    var ownedPanes: [TerminalPaneID: Pane]
    private var tree: TerminalSplitTree
    var isBroadcastInputEnabled = false
    /// The one subscriber to the finished commands of every pane this tab holds.
    @ObservationIgnored var onPaneCommandFinished: (@MainActor (TerminalTabCommandCompletion) -> Void)?
    private let make: (Pane, Int) -> Pane?
    private let install: (Pane) -> Void
    private let launch: (Pane, Pane) -> Void
    private let confirmation: MacTerminalCloseConfirmation
    private let closeTab: (TerminalPaneID, NSWindow?) -> Void
    private let changed: () -> Void

    init(id: TerminalTabID, root: Pane, make: @escaping (Pane, Int) -> Pane?,
         install: @escaping (Pane) -> Void, launch: @escaping (Pane, Pane) -> Void,
         confirmation: MacTerminalCloseConfirmation,
         closeTab: @escaping (TerminalPaneID, NSWindow?) -> Void, changed: @escaping () -> Void) {
        self.id = id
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
        shell.isLogicallyFocusedPaneProvider = { [weak self] in
            self.map { !$0.contains(id) || $0.focusedSessionID == id } ?? true
        }
        shell.splitRightRequested = { [weak self] in _ = self?.split(axis: .horizontal, from: id) }
        shell.splitDownRequested = { [weak self] in _ = self?.split(axis: .vertical, from: id) }
        shell.closeSplitPaneRequested = { [weak self] in self?.requestClosePane(id) }
        shell.closeTabRequested = shell.closeSplitPaneRequested
        shell.focusNextPaneRequested = { [weak self] in self?.focusNextPane() }
        shell.focusPreviousPaneRequested = { [weak self] in self?.focusPreviousPane() }
        shell.canSplitProvider = { [weak self] in self?.canSplit == true }
        shell.hasSplitsProvider = { [weak self] in self?.hasSplits == true }
        shell.toggleBroadcastInputRequested = { [weak self] in self?.toggleBroadcastInput() }
        shell.isBroadcastInputActiveProvider = { [weak self] in self?.isBroadcastInputEnabled == true }
        shell.broadcastTargetsProvider = { [weak self, weak pane] in
            guard let self, let pane, self.isBroadcastInputEnabled, self.hasSplits else { return [] }
            return self.panes.compactMap { other in
                other.id == pane.id ? nil : other.terminal
            }
        }
        pane.host.peerHosts = { [weak self] in self?.panes.map(\.host) ?? [] }
        reportCommands(of: pane)
    }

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

    /// Every pane joins a tab through `bind`, so this is the one place a pane's finished
    /// commands leave it, named by this tab while the pane is one of its leaves. The
    /// core reports each block once and none from the alternate screen (SwiftTerm
    /// ignores OSC 133 there), so the tab passes completions on as they come.
    private func reportCommands(of pane: Pane) {
        let id = pane.id
        pane.onCommandFinished = { [weak self, weak pane] completion in
            guard let self,
                  let pane,
                  self.contains(id),
                  let core = pane.core,
                  core.instanceID == completion.coreInstanceID else {
                return
            }
            self.onPaneCommandFinished?(.init(tabID: self.id, core: core, completion: completion))
        }
    }

    /// Keeps the owned panes that stay leaves of `restoredTree`, then installs `companions`.
    func restoreSplitLayout(tree restoredTree: TerminalSplitTree, companions: [Pane]) {
        let incoming = Set(companions.map(\.id))
        ownedPanes = ownedPanes.filter { restoredTree.leaves.contains($0.key) && !incoming.contains($0.key) }
        isBroadcastInputEnabled = false
        for companion in companions where companion !== primarySession {
            ownedPanes[companion.id] = companion
            bind(companion)
            install(companion)
        }
        tree = restoredTree
        syncFocusFlags()
    }

    var splitTree: TerminalSplitTree { tree }
    var rootNode: TerminalSplitTree.Node? { tree.root }
    var leafIDs: [TerminalPaneID] { tree.leaves }
    /// A pane ID. The tree always holds at least one leaf, so this never falls back to the tab.
    var focusedSessionID: TerminalPaneID {
        guard let paneID = tree.focused ?? tree.leaves.first else {
            preconditionFailure("TerminalSplitContainer has no leaves")
        }
        return paneID
    }
    var paneCount: Int { tree.leaves.count }
    var hasSplits: Bool { tree.leaves.count > 1 }
    var canSplit: Bool { tree.leaves.count < TerminalSplitTree.maxLeaves }

    var panes: [Pane] {
        tree.leaves.compactMap { session(for: $0) }
    }

    var companions: [Pane] {
        panes.filter { $0 !== primarySession }
    }

    func contains(_ sessionID: TerminalPaneID) -> Bool {
        session(for: sessionID) != nil
    }

    /// A pane belongs to this tab exactly while it is one of the layout's leaves. The
    /// anchor pane keeps the tab alive after it leaves, but is no longer one of its panes.
    func session(for paneID: TerminalPaneID) -> Pane? {
        guard tree.leaves.contains(paneID) else { return nil }
        if let owned = ownedPanes[paneID] { return owned }
        return primarySession.flatMap { $0.id == paneID ? $0 : nil }
    }

    var focusedSession: Pane? {
        tree.focused.flatMap { session(for: $0) } ?? panes.first
    }

    var displaySession: Pane {
        guard let focusedSession else {
            preconditionFailure("TerminalSplitContainer has no live sessions")
        }
        return focusedSession
    }

    @discardableResult
    func split(axis: TerminalSplitTree.Axis, from sourceSessionID: TerminalPaneID? = nil) -> Pane? {
        insertSplit(axis: axis, from: sourceSessionID, make: make)
    }

    func insertSplit(axis: TerminalSplitTree.Axis, from sourceSessionID: TerminalPaneID?,
                     make: (Pane, Int) -> Pane?) -> Pane? {
        let targetID = sourceSessionID ?? focusedSessionID
        guard canSplit, contains(targetID), let focused = session(for: targetID),
              let companion = make(focused, paneCount),
              session(for: companion.id) == nil else { return nil }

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

    /// Starts a new pane in `oldID`'s slot. The layout, pane count and tab identity are
    /// unchanged, so a full tab can replace any of its panes.
    @discardableResult
    func replaceLeaf(_ oldID: TerminalPaneID) -> Pane? {
        guard contains(oldID), let old = session(for: oldID),
              let slot = tree.leaves.firstIndex(of: oldID),
              let pane = make(old, slot), session(for: pane.id) == nil else { return nil }
        var updatedTree = tree
        guard updatedTree.replaceLeaf(oldID, with: pane.id) else { return nil }
        tree = updatedTree
        ownedPanes.removeValue(forKey: oldID)
        ownedPanes[pane.id] = pane
        old.didLeaveSplit()
        bind(pane)
        install(pane)
        syncFocusFlags()
        launch(pane, old)
        changed()
        return pane
    }

    func focus(_ sessionID: TerminalPaneID, makeFirstResponder: Bool = true) {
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
            for pane in panes where pane.id != target.id {
                pane.terminal.cancelPendingFocusRequest()
            }
            if makeFirstResponder {
                if target.terminal.isCanvasInteractive {
                    target.terminal.requestFocusWhenAttached()
                } else {
                    for pane in panes where pane.id != target.id {
                        pane.terminal.resignInputResponderIfOwned()
                    }
                }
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
        of sessionID: TerminalPaneID? = nil,
        direction: TerminalSplitTree.Direction
    ) -> TerminalPaneID? {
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
    func requestClosePane(_ sessionID: TerminalPaneID? = nil, in preferredWindow: NSWindow? = nil) {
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
    func removeForgottenPane(_ sessionID: TerminalPaneID) {
        guard hasSplits, tree.leaves.contains(sessionID), let target = session(for: sessionID) else {
            return
        }
        guard target.currentAttachmentIdentity == nil else { return }
        removeSettledPane(sessionID)
    }

    func removeSettledPane(_ targetID: TerminalPaneID) {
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
