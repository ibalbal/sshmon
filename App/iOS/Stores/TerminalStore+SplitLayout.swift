import CoreGraphics
import Foundation
import SSHMonCore

/// Split-tree geometry, pane selection/focus, companion pane modes, and broadcast-input targeting for `TerminalStore`.
extension TerminalStore {
    func updateLayout(
        previousActiveID: UUID? = nil,
        previousHadResponder: Bool? = nil,
        persist: Bool = true,
        _ mutate: (inout WorkspaceLayout) -> Void
    ) {
        let oldActiveID = previousActiveID ?? activeSession?.id
        let hadResponder = previousHadResponder ?? (activeSession?.isHostFirstResponder == true)
        var next = layout
        mutate(&next)
        if !next.isPresenting { next.viewportSize = .zero }
        guard next != layout else { return }
        let structuralChanged = next.splitTree != layout.splitTree
            || next.companionPane != layout.companionPane
            || next.companionFraction != layout.companionFraction
        layout = next
        if let authorized = broadcastAuthorizedPanes, !canBroadcastInput || Set(visibleSessionIDs) != authorized {
            broadcastAuthorizedPanes = nil
        }
        let nextActive = activeSession
        if oldActiveID != nextActive?.id
            || (hadResponder && nextActive != nil && nextActive?.isHostFirstResponder == false) {
            onActiveSessionHandoff?(hadResponder, nextActive)
        }
        if persist && structuralChanged {
            persistWorkspaceLayoutIfVerified()
        }
    }

    public var splitTree: TerminalSplitTree? { layout.splitTree }
    public var companionPane: CompanionPaneKind? { layout.companionPane }
    public var companionFraction: Double { layout.companionFraction }
    public var isCompactWidth: Bool { layout.isCompactWidth }
    public var workspaceViewportSize: CGSize { layout.viewportSize }
    public var isBroadcastInputEnabled: Bool { broadcastAuthorizedPanes != nil }
    public var isPresentingWorkspace: Bool {
        get { layout.isPresenting }
        set { updateLayout(persist: false) { $0.isPresenting = newValue } }
    }

    public var splitLeafIDs: [UUID] { layout.splitTree?.leaves ?? [] }
    public var canSplitTerminal: Bool {
        (layout.splitTree?.leaves.count ?? 0) > 0 && (layout.splitTree?.leaves.count ?? 0) < maxTerminalLeaves
    }
    public var activeSession: MobileTerminalSessionController? {
        (layout.splitTree?.focused.flatMap(session(for:))) ?? (layout.splitTree?.leaves.first.flatMap(session(for:)))
    }
    public var selectedSessionID: UUID? {
        get { activeSession?.id }
        set {
            if let newValue { _ = selectSession(newValue) }
            else if sessions.isEmpty { updateLayout { $0.splitTree = nil; $0.companionPane = nil } }
        }
    }

    public var splitMode: SplitWorkspaceMode {
        switch layout.companionPane {
        case .telemetry: .telemetryAndTerminal; case .diff: .diffAndTerminal; case .sftp: .sftpAndTerminal
        case nil: (layout.splitTree?.leaves.count ?? 0) > 1 ? .sideBySideTerminals : .single
        }
    }

    public var usesSplitWorkspace: Bool { layout.companionPane != nil || (layout.splitTree?.leaves.count ?? 0) > 1 }
    public var displayedLayout: TerminalSplitWorkspaceLayout {
        TerminalSplitWorkspaceLayout.compute(
            viewportSize: layout.viewportSize, isPresenting: layout.isPresenting,
            isCompactWidth: layout.isCompactWidth, companionPane: layout.companionPane,
            companionFraction: layout.companionFraction, splitTree: layout.splitTree,
            activeSessionID: activeSession?.id, validSessionIDs: Set(sessions.map(\.id))
        )
    }
    public var visibleTerminalSessions: [MobileTerminalSessionController] { displayedLayout.panes.compactMap { session(for: $0.sessionID) } }
    public var visibleSessionIDs: [UUID] { visibleTerminalSessions.map(\.id) }
    public func isSessionVisibleInWorkspace(_ sessionID: UUID) -> Bool { visibleSessionIDs.contains(sessionID) }
    public var canBroadcastInput: Bool { !layout.isCompactWidth && layout.companionPane == nil && visibleTerminalSessions.count >= 2 }

    // MARK: - Selection, Focus & Split Operations

    @discardableResult
    public func selectSession(_ id: UUID) -> Bool {
        guard session(for: id) != nil else { return false }
        var tree = layout.splitTree ?? TerminalSplitTree(leaf: id)
        if layout.splitTree != nil {
            if tree.leaves.contains(id) { tree.focus(id) }
            else if let target = tree.focused ?? tree.leaves.first { guard tree.replaceLeaf(target, with: id) else { return false } }
            else { tree = TerminalSplitTree(leaf: id) }
        }
        updateLayout { $0.splitTree = tree }
        return true
    }

    @discardableResult
    public func focusSession(id: UUID) -> Bool {
        guard var tree = layout.splitTree, tree.leaves.contains(id), session(for: id) != nil else { return false }
        tree.focus(id); updateLayout { $0.splitTree = tree }
        return true
    }

    public func neighborSessionID(of sessionID: UUID? = nil, direction: TerminalSplitTree.Direction) -> UUID? {
        guard let tree = layout.splitTree, let sourceID = sessionID ?? tree.focused ?? tree.leaves.first else { return nil }
        return tree.neighbor(of: sourceID, direction)
    }

    @discardableResult
    public func focusNeighbor(_ direction: TerminalSplitTree.Direction) -> UUID? {
        guard let next = neighborSessionID(direction: direction), focusSession(id: next) else { return nil }
        return next
    }

    @discardableResult
    public func splitSession(
        _ targetLeafID: UUID, axis: TerminalSplitTree.Axis = .horizontal, inserting sessionID: UUID, before: Bool = false
    ) -> Bool {
        guard session(for: targetLeafID) != nil, session(for: sessionID) != nil,
              var tree = layout.splitTree, tree.leaves.count < maxTerminalLeaves,
              tree.leaves.contains(targetLeafID), !tree.leaves.contains(sessionID) else { return false }
        let beforeCount = tree.leaves.count
        tree.split(targetLeafID, axis: axis, inserting: sessionID, before: before)
        guard tree.leaves.count == beforeCount + 1, tree.leaves.contains(sessionID) else { return false }
        updateLayout { next in next.companionPane = nil; next.splitTree = tree }
        return true
    }

    @discardableResult
    public func openSessionInSplit(_ sessionID: UUID, axis: TerminalSplitTree.Axis = .horizontal, before: Bool = false) -> Bool {
        guard session(for: sessionID) != nil else { return false }
        guard var tree = layout.splitTree else {
            updateLayout { $0.companionPane = nil; $0.splitTree = TerminalSplitTree(leaf: sessionID) }; return true
        }
        if tree.leaves.contains(sessionID) {
            tree.focus(sessionID); updateLayout { $0.companionPane = nil; $0.splitTree = tree }; return true
        }
        guard let targetID = tree.focused ?? tree.leaves.first else { return false }
        return splitSession(targetID, axis: axis, inserting: sessionID, before: before)
    }

    public func canOpenInRightSplit(_ sessionID: UUID) -> Bool {
        guard maxTerminalLeaves >= 2, session(for: sessionID) != nil, sessionID != activeSession?.id else { return false }
        if layout.companionPane == nil, splitLeafIDs.contains(sessionID) { return false }
        return true
    }

    @discardableResult
    public func openSessionInRightSplit(_ sessionID: UUID) -> Bool {
        guard canOpenInRightSplit(sessionID) else { return false }
        guard var tree = layout.splitTree else {
            updateLayout { $0.companionPane = nil; $0.splitTree = TerminalSplitTree(leaf: sessionID) }; return true
        }
        if tree.leaves.count == 1, let leftID = tree.leaves.first {
            tree.split(leftID, axis: .horizontal, inserting: sessionID, before: false)
            guard tree.leaves.count == 2 else { return false }
        } else if tree.leaves.count == 2 {
            guard tree.replaceLeaf(tree.leaves[1], with: sessionID) else { return false }
            tree.focus(sessionID)
        } else {
            let anchorID = tree.focused ?? tree.leaves[0]
            var dual = TerminalSplitTree(leaf: anchorID)
            dual.split(anchorID, axis: .horizontal, inserting: sessionID, before: false)
            guard dual.leaves.count == 2 else { return false }
            tree = dual
        }
        updateLayout { $0.companionPane = nil; $0.splitTree = tree }
        return true
    }

    @discardableResult
    public func splitNewSession(
        from targetLeafID: UUID? = nil, axis: TerminalSplitTree.Axis = .horizontal,
        before: Bool = false, makeSession: () -> MobileTerminalSessionController?
    ) -> MobileTerminalSessionController? {
        guard let tree = layout.splitTree, tree.leaves.count < maxTerminalLeaves,
              let resolvedTargetID = targetLeafID ?? tree.focused ?? tree.leaves.first,
              tree.leaves.contains(resolvedTargetID), session(for: resolvedTargetID) != nil else { return nil }
        guard let newSession = makeSession(),
              !sessions.contains(where: { $0.id == newSession.id }),
              !tree.leaves.contains(newSession.id) else { return nil }
        var updatedTree = tree
        let beforeCount = updatedTree.leaves.count
        updatedTree.split(resolvedTargetID, axis: axis, inserting: newSession.id, before: before)
        guard updatedTree.leaves.count == beforeCount + 1, updatedTree.leaves.contains(newSession.id),
              registerSession(newSession, select: false) else { return nil }
        updateLayout { next in next.companionPane = nil; next.splitTree = updatedTree }
        return newSession
    }

    public func setSplitRatio(_ ratio: Double, splitID: UUID) {
        guard var tree = layout.splitTree else { return }; tree.setRatio(ratio, split: splitID); updateLayout { $0.splitTree = tree }
    }
    public func resetSplitRatio(splitID: UUID) { setSplitRatio(0.5, splitID: splitID) }
    public func equalizeSplits() {
        guard var tree = layout.splitTree else { return }; tree.equalize(); updateLayout { $0.splitTree = tree }
    }
    public func setCompanionPane(_ pane: CompanionPaneKind?) {
        updateLayout { if let pane { $0.splitTree = collapsedSingleLeafTree(); $0.companionPane = pane } else { $0.companionPane = nil } }
    }
    public func setCompanionFraction(_ ratio: Double) {
        updateLayout { $0.companionFraction = ratio.isFinite ? min(0.72, max(0.28, ratio)) : 0.50 }
    }
    public func resetCompanionFraction() { setCompanionFraction(0.50) }
    public func setCompactWidth(_ compact: Bool) { updateLayout(persist: false) { $0.isCompactWidth = compact } }
    public func updateWorkspaceViewport(size: CGSize, isCompactWidth: Bool) {
        let sanitized = CGSize(width: size.width.isFinite ? max(0, size.width) : 0, height: size.height.isFinite ? max(0, size.height) : 0)
        updateLayout(persist: false) { $0.viewportSize = sanitized; $0.isCompactWidth = isCompactWidth }
    }

    public func setWorkspaceMode(_ mode: SplitWorkspaceMode) {
        switch mode {
        case .single:
            updateLayout { next in next.companionPane = nil; next.splitTree = collapsedSingleLeafTree() }
        case .sideBySideTerminals:
            updateLayout { next in
                next.companionPane = nil
                if next.splitTree == nil, let first = sessions.first { next.splitTree = TerminalSplitTree(leaf: first.id) }
            }
            if (layout.splitTree?.leaves.count ?? 0) < 2 {
                if let other = sessions.first(where: { !splitLeafIDs.contains($0.id) }) { _ = openSessionInRightSplit(other.id) }
                else if let active = activeSession { _ = duplicateSessionIntoSplit(active) }
            }
        case .telemetryAndTerminal: setCompanionPane(.telemetry)
        case .diffAndTerminal: setCompanionPane(.diff)
        case .sftpAndTerminal: setCompanionPane(.sftp)
        }
    }

    public func toggleSplitModeOnRegularWidth() {
        switch splitMode {
        case .single:
            if let other = sessions.first(where: { !splitLeafIDs.contains($0.id) }), openSessionInRightSplit(other.id) { return }
            if let active = activeSession {
                if active.serverID != nil { setWorkspaceMode(.telemetryAndTerminal) } else { _ = duplicateSessionIntoSplit(active) }
            }
        case .sideBySideTerminals: setWorkspaceMode(activeSession?.serverID != nil ? .telemetryAndTerminal : .single)
        case .telemetryAndTerminal: setWorkspaceMode(.diffAndTerminal)
        case .diffAndTerminal: setWorkspaceMode(.sftpAndTerminal)
        case .sftpAndTerminal: setWorkspaceMode(.single)
        }
    }

    public func selectSessionByNumber(_ oneBasedIndex: Int) {
        let idx = oneBasedIndex - 1
        guard idx >= 0, idx < sessions.count else { return }
        _ = selectSession(sessions[idx].id)
    }

    public func setBroadcastInputEnabled(_ enabled: Bool) {
        broadcastAuthorizedPanes = (enabled && canBroadcastInput) ? Set(visibleSessionIDs) : nil
    }
    public func toggleBroadcastInput() { setBroadcastInputEnabled(!isBroadcastInputEnabled) }

    public func broadcastTargets(from sender: MobileTerminalSessionController) -> [MobileTerminalSessionController] {
        guard let authorized = broadcastAuthorizedPanes, canBroadcastInput, !sender.isPTYInputLocked else { return [] }
        let displayed = visibleTerminalSessions
        guard displayed.contains(where: { $0.id == sender.id }) else { return [] }
        var seen: Set<UUID> = [sender.id]
        return displayed.filter { authorized.contains($0.id) && !$0.isPTYInputLocked && seen.insert($0.id).inserted }
    }

    public func dispatchBroadcastInput(_ input: TerminalInput, from sender: MobileTerminalSessionController) {
        for target in broadcastTargets(from: sender) { deliverBroadcastInput(target, input) }
    }

    private func collapsedSingleLeafTree() -> TerminalSplitTree? {
        if let focusedID = selectedSessionID { return TerminalSplitTree(leaf: focusedID) }
        return sessions.first.map { TerminalSplitTree(leaf: $0.id) }
    }
}
