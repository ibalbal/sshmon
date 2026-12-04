import AppKit
import Foundation
import Observation
import SSHMonCore

/// Manages a recursive binary tree of split terminal panes inside a single workspace tab,
/// supporting both same-server and cross-server split panes plus `⌥⌘I` Broadcast Input.
@MainActor
@Observable
final class TerminalSplitContainer {
    static let minRatio: CGFloat = 0.2
    static let maxRatio: CGFloat = 0.8
    static let defaultRatio: CGFloat = 0.5
    static let maxPanesPerTab: Int = 6

    @ObservationIgnored private weak var primarySession: SSHTerminalSession?
    @ObservationIgnored let primarySessionID: UUID
    private var ownedCompanions: [UUID: SSHTerminalSession] = [:]
    private var layoutRoot: LayoutNode
    private(set) var focusedSessionID: UUID
    private(set) var isBroadcastInputEnabled = false
    @ObservationIgnored private var isDispatchingBroadcast = false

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

    var hasCrossServerPanes: Bool {
        let serverIDs = Set(panes.map(\.server.id))
        return serverIDs.count > 1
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

    func forwardBroadcastInput(from sourceSessionID: UUID, data: ArraySlice<UInt8>) {
        guard isBroadcastInputEnabled, hasSplits, !data.isEmpty, !isDispatchingBroadcast else { return }
        isDispatchingBroadcast = true
        defer { isDispatchingBroadcast = false }
        for pane in panes where pane.id != sourceSessionID {
            if pane.isDemo {
                if let text = String(bytes: data, encoding: .utf8) {
                    pane.terminal.feed(text: text)
                }
            } else if pane.status == .connected, pane.terminal.acceptsShellInput {
                pane.terminal.sendBroadcastBytes(data)
            }
        }
    }

    func broadcastShellCommand(_ rawCommand: String, execute: Bool = true) {
        let sanitized = String(rawCommand.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\0" })
        guard !sanitized.isEmpty else { return }
        isDispatchingBroadcast = true
        defer { isDispatchingBroadcast = false }
        for pane in panes {
            pane.sendSinglePaneShellCommand(sanitized, execute: execute)
        }
    }

    func markAllRead() {
        for pane in panes { pane.markRead() }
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
    func split(
        axis: SplitAxis,
        from sourceSessionID: UUID? = nil,
        server targetServer: ServerDefinition? = nil
    ) -> SSHTerminalSession? {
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

        let resolvedServer = targetServer ?? focused.server
        let isSameServer = (resolvedServer.id == focused.server.id)
        let nextPaneOrdinal = companions.count + 1
        let companion = primary.makeCompanionSplitSession(
            for: resolvedServer,
            paneSlot: nextPaneOrdinal
        )
        if isSameServer, let cwd = focused.currentWorkingDirectoryForNewTab, !cwd.isEmpty {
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

        let shouldAutoStart = focused.hasStarted || primary.hasStarted || !isSameServer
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
            if makeFirstResponder {
                target.terminal.requestFocusWhenAttached()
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
        for pane in panes { pane.refreshDimensions() }
    }

    func resetRatio(splitID: UUID) {
        updateRatio(splitID: splitID, ratio: Self.defaultRatio)
    }

    @discardableResult
    func closePane(_ sessionID: UUID? = nil) -> Bool {
        let targetID = sessionID ?? focusedSessionID
        guard hasSplits, layoutRoot.contains(targetID) else { return false }
        let removal = layoutRoot.removingLeaf(targetID)
        guard removal.removed, let remaining = removal.remaining else { return false }

        let hostWindow = session(for: targetID)?.terminal.window ?? primarySession?.terminal.window
        layoutRoot = remaining
        if !hasSplits && isBroadcastInputEnabled {
            isBroadcastInputEnabled = false
        }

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
        for pane in panes { pane.refreshDimensions() }
        return true
    }

    func stopAllCompanionsAndReset() {
        let currentCompanions = Array(ownedCompanions.values)
        ownedCompanions.removeAll()
        layoutRoot = .leaf(primarySessionID)
        focusedSessionID = primarySessionID
        isBroadcastInputEnabled = false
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
