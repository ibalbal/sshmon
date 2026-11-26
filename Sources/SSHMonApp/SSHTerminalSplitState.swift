import AppKit
import Foundation
import Observation

enum SplitAxis: String, CaseIterable, Equatable, Sendable {
    /// Side-by-side split (left / right), triggered by `⌘D`.
    case horizontal
    /// Stacked split (top / bottom), triggered by `⌘⇧D`.
    case vertical
}

indirect enum SplitNode {
    case leaf(SSHTerminalSession)
    case split(id: UUID, axis: SplitAxis, first: SplitNode, second: SplitNode, ratio: CGFloat)
}

/// Manages a recursive binary tree of split terminal panes inside a single workspace tab.
/// When unsplit (`hasSplits == false`), holds only the primary session ID with zero extra allocations.
@MainActor
@Observable
final class TerminalSplitContainer {
    static let minRatio: CGFloat = 0.2
    static let maxRatio: CGFloat = 0.8
    static let defaultRatio: CGFloat = 0.5
    static let maxPanesPerTab: Int = 6

    fileprivate indirect enum LayoutNode: Equatable {
        case leaf(UUID)
        case split(id: UUID, axis: SplitAxis, first: LayoutNode, second: LayoutNode, ratio: CGFloat)

        var leafIDs: [UUID] {
            switch self {
            case .leaf(let id):
                return [id]
            case .split(_, _, let first, let second, _):
                return first.leafIDs + second.leafIDs
            }
        }

        var leafCount: Int {
            switch self {
            case .leaf:
                return 1
            case .split(_, _, let first, let second, _):
                return first.leafCount + second.leafCount
            }
        }

        func contains(_ targetID: UUID) -> Bool {
            switch self {
            case .leaf(let id):
                return id == targetID
            case .split(_, _, let first, let second, _):
                return first.contains(targetID) || second.contains(targetID)
            }
        }

        func replacingLeaf(_ targetID: UUID, with replacement: LayoutNode) -> (node: LayoutNode, replaced: Bool) {
            switch self {
            case .leaf(let id):
                if id == targetID {
                    return (replacement, true)
                }
                return (self, false)
            case .split(let id, let axis, let first, let second, let ratio):
                let firstRes = first.replacingLeaf(targetID, with: replacement)
                if firstRes.replaced {
                    return (.split(id: id, axis: axis, first: firstRes.node, second: second, ratio: ratio), true)
                }
                let secondRes = second.replacingLeaf(targetID, with: replacement)
                if secondRes.replaced {
                    return (.split(id: id, axis: axis, first: first, second: secondRes.node, ratio: ratio), true)
                }
                return (self, false)
            }
        }

        func updatingRatio(splitID: UUID, ratio nextRatio: CGFloat) -> (node: LayoutNode, updated: Bool) {
            switch self {
            case .leaf:
                return (self, false)
            case .split(let id, let axis, let first, let second, let currentRatio):
                if id == splitID {
                    return (.split(id: id, axis: axis, first: first, second: second, ratio: nextRatio), currentRatio != nextRatio)
                }
                let firstRes = first.updatingRatio(splitID: splitID, ratio: nextRatio)
                if firstRes.updated {
                    return (.split(id: id, axis: axis, first: firstRes.node, second: second, ratio: currentRatio), true)
                }
                let secondRes = second.updatingRatio(splitID: splitID, ratio: nextRatio)
                if secondRes.updated {
                    return (.split(id: id, axis: axis, first: first, second: secondRes.node, ratio: currentRatio), true)
                }
                return (self, false)
            }
        }

        /// Removes `targetID` leaf and returns the surviving tree plus the preferred neighbor leaf ID to focus.
        func removingLeaf(_ targetID: UUID) -> (remaining: LayoutNode?, preferredFocusID: UUID?, removed: Bool) {
            switch self {
            case .leaf(let id):
                if id == targetID {
                    return (nil, nil, true)
                }
                return (self, nil, false)
            case .split(let id, let axis, let first, let second, let ratio):
                if case .leaf(let leftID) = first, leftID == targetID {
                    return (second, second.leafIDs.first, true)
                }
                if case .leaf(let rightID) = second, rightID == targetID {
                    return (first, first.leafIDs.last, true)
                }
                let firstRes = first.removingLeaf(targetID)
                if firstRes.removed {
                    if let survivingFirst = firstRes.remaining {
                        return (
                            .split(id: id, axis: axis, first: survivingFirst, second: second, ratio: ratio),
                            firstRes.preferredFocusID ?? second.leafIDs.first,
                            true
                        )
                    }
                    return (second, firstRes.preferredFocusID ?? second.leafIDs.first, true)
                }
                let secondRes = second.removingLeaf(targetID)
                if secondRes.removed {
                    if let survivingSecond = secondRes.remaining {
                        return (
                            .split(id: id, axis: axis, first: first, second: survivingSecond, ratio: ratio),
                            secondRes.preferredFocusID ?? first.leafIDs.last,
                            true
                        )
                    }
                    return (first, secondRes.preferredFocusID ?? first.leafIDs.last, true)
                }
                return (self, nil, false)
            }
        }
    }

    @ObservationIgnored private weak var primarySession: SSHTerminalSession?
    @ObservationIgnored private let primarySessionID: UUID
    private var ownedCompanions: [UUID: SSHTerminalSession] = [:]
    private var layoutRoot: LayoutNode
    private(set) var focusedSessionID: UUID

    init(primarySession: SSHTerminalSession) {
        self.primarySession = primarySession
        self.primarySessionID = primarySession.id
        self.layoutRoot = .leaf(primarySession.id)
        self.focusedSessionID = primarySession.id
    }

    static func clampRatio(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite else { return defaultRatio }
        return min(maxRatio, max(minRatio, raw))
    }

    var paneCount: Int { layoutRoot.leafCount }
    var hasSplits: Bool { layoutRoot.leafCount > 1 }
    var canSplit: Bool { layoutRoot.leafCount < Self.maxPanesPerTab }

    var panes: [SSHTerminalSession] {
        layoutRoot.leafIDs.compactMap { session(for: $0) }
    }

    var companions: [SSHTerminalSession] {
        Array(ownedCompanions.values)
    }

    func contains(_ sessionID: UUID) -> Bool {
        layoutRoot.contains(sessionID) && session(for: sessionID) != nil
    }

    func session(for id: UUID) -> SSHTerminalSession? {
        if id == primarySessionID {
            return primarySession
        }
        return ownedCompanions[id]
    }

    var focusedSession: SSHTerminalSession? {
        if let current = session(for: focusedSessionID), layoutRoot.contains(focusedSessionID) {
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
        panes.filter { !$0.isDemo && ($0.status == .connected || $0.status == .connecting) }.count
    }

    var hasActiveConnections: Bool {
        activeConnectionCount > 0
    }

    var ownsInputResponder: Bool {
        panes.contains { $0.terminal.ownsInputResponder }
    }

    var anyBellActive: Bool {
        panes.contains { $0.bellActive }
    }

    var anyUnreadOutput: Bool {
        panes.contains { $0.hasUnreadOutput }
    }

    var anyCompletedUnreadTask: Bool {
        panes.contains { $0.hasCompletedUnreadTask }
    }

    func markAllRead() {
        for pane in panes {
            pane.markRead()
        }
        primarySession?.markRead()
    }

    func reconnectDisconnectedPanes(focusOnPrimaryTarget: Bool = true) {
        let target = displaySession
        if !target.isDemo && target.status != .connected && target.status != .connecting {
            target.start(focusOnConnect: focusOnPrimaryTarget)
        }
        for pane in panes where pane.id != target.id {
            if !pane.isDemo && (pane.status == .ended || pane.status == .failed || pane.status == .idle) {
                pane.start(focusOnConnect: false)
            }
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
        for pane in panes {
            pane.refreshDimensions()
        }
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

    var rootNode: SplitNode? {
        buildSplitNode(from: layoutRoot)
    }

    private func buildSplitNode(from layout: LayoutNode) -> SplitNode? {
        switch layout {
        case .leaf(let id):
            guard let resolved = session(for: id) else { return nil }
            return .leaf(resolved)
        case .split(let id, let axis, let first, let second, let ratio):
            let builtFirst = buildSplitNode(from: first)
            let builtSecond = buildSplitNode(from: second)
            switch (builtFirst, builtSecond) {
            case (.some(let lhs), .some(let rhs)):
                return .split(id: id, axis: axis, first: lhs, second: rhs, ratio: ratio)
            case (.some(let lhs), .none):
                return lhs
            case (.none, .some(let rhs)):
                return rhs
            case (.none, .none):
                return nil
            }
        }
    }

    @discardableResult
    func split(axis: SplitAxis, from sourceSessionID: UUID? = nil) -> SSHTerminalSession? {
        guard canSplit, let primary = primarySession else { return nil }
        let targetID: UUID
        if let sourceSessionID, contains(sourceSessionID) {
            targetID = sourceSessionID
        } else if contains(focusedSessionID) {
            targetID = focusedSessionID
        } else if let firstID = layoutRoot.leafIDs.first, contains(firstID) {
            targetID = firstID
        } else {
            return nil
        }
        guard let focused = session(for: targetID) else { return nil }

        let companion = primary.makeCompanionSplitSession()
        if let cwd = focused.currentWorkingDirectoryForNewTab, !cwd.isEmpty {
            companion.queueInitialDirectory(cwd)
        }
        ownedCompanions[companion.id] = companion
        primary.wireCompanionSplitSession(companion)

        let splitNode = LayoutNode.split(
            id: UUID(),
            axis: axis,
            first: .leaf(targetID),
            second: .leaf(companion.id),
            ratio: Self.defaultRatio
        )
        let replaced = layoutRoot.replacingLeaf(targetID, with: splitNode)
        guard replaced.replaced else {
            ownedCompanions.removeValue(forKey: companion.id)
            return nil
        }
        layoutRoot = replaced.node
        focusedSessionID = companion.id
        syncFocusFlags()

        let shouldAutoStart = focused.hasStarted || primary.hasStarted
        if shouldAutoStart {
            if companion.isDemo {
                companion.showPreview()
                if let window = focused.terminal.window ?? primary.terminal.window {
                    DispatchQueue.main.async { [weak companion, weak window] in
                        guard let companion, let window else { return }
                        window.contentView?.layoutSubtreeIfNeeded()
                        companion.applyMetalRendererPreference()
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
        if focusedSessionID != sessionID {
            focusedSessionID = sessionID
        }
        if let target = session(for: sessionID) {
            target.markRead()
            syncFocusFlags()
            if makeFirstResponder, let window = target.terminal.window, window.firstResponder !== target.terminal {
                window.makeFirstResponder(target.terminal)
            }
        }
    }

    func focusNextPane() {
        let ordered = panes
        guard ordered.count > 1 else { return }
        let currentIdx = ordered.firstIndex(where: { $0.id == focusedSessionID }) ?? 0
        let next = ordered[(currentIdx + 1) % ordered.count]
        focus(next.id, makeFirstResponder: true)
    }

    func focusPreviousPane() {
        let ordered = panes
        guard ordered.count > 1 else { return }
        let currentIdx = ordered.firstIndex(where: { $0.id == focusedSessionID }) ?? 0
        let prev = ordered[(currentIdx - 1 + ordered.count) % ordered.count]
        focus(prev.id, makeFirstResponder: true)
    }

    func updateRatio(splitID: UUID, ratio: CGFloat) {
        let clamped = Self.clampRatio(ratio)
        let result = layoutRoot.updatingRatio(splitID: splitID, ratio: clamped)
        guard result.updated else { return }
        layoutRoot = result.node
        for pane in panes {
            pane.refreshDimensions()
        }
    }

    func resetRatio(splitID: UUID) {
        updateRatio(splitID: splitID, ratio: Self.defaultRatio)
    }

    /// Closes the specified split pane if more than one pane exists in this tab.
    /// Returns `true` if a split pane was closed, or `false` if only a single pane remains (caller should close the tab).
    @discardableResult
    func closePane(_ sessionID: UUID? = nil) -> Bool {
        let targetID = sessionID ?? focusedSessionID
        guard hasSplits, layoutRoot.contains(targetID) else { return false }
        let removal = layoutRoot.removingLeaf(targetID)
        guard removal.removed, let remaining = removal.remaining else { return false }

        let hostWindow = session(for: targetID)?.terminal.window ?? primarySession?.terminal.window
        layoutRoot = remaining

        if let removedCompanion = ownedCompanions.removeValue(forKey: targetID) {
            removedCompanion.isPresented = false
            removedCompanion.inputFocused = false
            removedCompanion.stopSinglePane()
        } else if targetID == primarySessionID, let primary = primarySession {
            primary.inputFocused = false
            primary.stopSinglePane()
        }

        let nextID = removal.preferredFocusID
            ?? remaining.leafIDs.first
            ?? primarySessionID
        focusedSessionID = nextID
        syncFocusFlags()

        if let nextSession = session(for: nextID) {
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
        for pane in panes {
            pane.refreshDimensions()
        }
        return true
    }

    /// Stops all companion split sessions and resets the split container back to the primary session.
    func stopAllCompanionsAndReset() {
        let currentCompanions = Array(ownedCompanions.values)
        ownedCompanions.removeAll()
        layoutRoot = .leaf(primarySessionID)
        focusedSessionID = primarySessionID
        for companion in currentCompanions {
            companion.isPresented = false
            companion.inputFocused = false
            companion.stopSinglePane()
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
