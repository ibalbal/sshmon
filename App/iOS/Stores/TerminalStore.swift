import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import UIKit

@Observable
@MainActor
public final class TerminalStore {
    public enum SplitWorkspaceMode: String, Codable, CaseIterable, Sendable {
        case single, sideBySideTerminals, telemetryAndTerminal, diffAndTerminal, sftpAndTerminal

        public var title: String {
            switch self {
            case .single: "单屏终端"; case .sideBySideTerminals: "双终端分屏"
            case .telemetryAndTerminal: "监控 + 终端"; case .diffAndTerminal: "Diff + 终端"; case .sftpAndTerminal: "文件 + 终端"
            }
        }
        public var iconName: String {
            switch self {
            case .single: "rectangle"; case .sideBySideTerminals: "rectangle.split.2x1"
            case .telemetryAndTerminal: "sidebar.left"; case .diffAndTerminal: "doc.text.magnifyingglass"; case .sftpAndTerminal: "folder"
            }
        }
    }

    public enum CompanionPaneKind: String, Codable, CaseIterable, Sendable { case telemetry, diff, sftp }

    private struct WorkspaceLayout: Equatable {
        var splitTree: TerminalSplitTree?; var companionPane: CompanionPaneKind?
        var companionFraction: Double = 0.50; var isCompactWidth = false
        var viewportSize: CGSize = .zero; var isPresenting = false
    }

    public static var defaultMaxTerminalLeaves: Int {
        UIDevice.current.userInterfaceIdiom == .pad ? TerminalSplitTree.maxLeaves : 2
    }

    public let appearanceStore: TerminalAppearanceStore
    public let maxTerminalLeaves: Int
    public private(set) var sessions: [MobileTerminalSessionController] = []
    private var layout = WorkspaceLayout()
    private var broadcastAuthorizedPanes: Set<UUID>?
    public private(set) var recentHostIDs: [UUID] = []

    /// Callback invoked when `⌘T` is pressed on an external keyboard so the workspace presents `NewTerminalSessionSheet`.
    @ObservationIgnored public var onRequestNewSessionSheet: (@MainActor () -> Void)?
    /// Host callback invoked synchronously when the active session changes so the workspace host coordinates first responder.
    @ObservationIgnored public var onActiveSessionHandoff: (@MainActor (_ previousHadFirstResponder: Bool, _ nextSession: MobileTerminalSessionController?) -> Void)?
    @ObservationIgnored private let deliverInput: @MainActor (MobileTerminalSessionController, Data) -> Void

    public init(
        appearanceStore: TerminalAppearanceStore,
        maxTerminalLeaves: Int = TerminalStore.defaultMaxTerminalLeaves,
        deliverInput: @escaping @MainActor (MobileTerminalSessionController, Data) -> Void = { $0.sendData($1) }
    ) {
        self.appearanceStore = appearanceStore
        self.maxTerminalLeaves = min(TerminalSplitTree.maxLeaves, max(1, maxTerminalLeaves))
        self.deliverInput = deliverInput
        if let raw = UserDefaults.standard.array(forKey: "ios.terminal.recentHosts.v1") as? [String] {
            recentHostIDs = raw.compactMap(UUID.init(uuidString:))
        }
    }

    private func recordRecentHost(_ hostID: UUID) {
        recentHostIDs.removeAll { $0 == hostID }
        recentHostIDs.insert(hostID, at: 0)
        if recentHostIDs.count > 5 { recentHostIDs = Array(recentHostIDs.prefix(5)) }
        UserDefaults.standard.set(recentHostIDs.map(\.uuidString), forKey: "ios.terminal.recentHosts.v1")
    }

    private func updateLayout(
        previousActiveID: UUID? = nil,
        previousHadResponder: Bool? = nil,
        _ mutate: (inout WorkspaceLayout) -> Void
    ) {
        let oldActiveID = previousActiveID ?? activeSession?.id
        let hadResponder = previousHadResponder ?? (activeSession?.terminalView.isFirstResponder == true)
        var next = layout
        mutate(&next)
        if !next.isPresenting { next.viewportSize = .zero }
        guard next != layout else { return }
        layout = next
        if let authorized = broadcastAuthorizedPanes, !canBroadcastInput || Set(visibleSessionIDs) != authorized {
            broadcastAuthorizedPanes = nil
        }
        let nextActive = activeSession
        if oldActiveID != nextActive?.id
            || (hadResponder && nextActive != nil && nextActive?.terminalView.isFirstResponder == false) {
            onActiveSessionHandoff?(hadResponder, nextActive)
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
        set { updateLayout { $0.isPresenting = newValue } }
    }

    public func session(for id: UUID) -> MobileTerminalSessionController? { sessions.first(where: { $0.id == id }) }
    public var splitLeafIDs: [UUID] { layout.splitTree?.leaves ?? [] }
    public var canSplitTerminal: Bool { (layout.splitTree?.leaves.count ?? 0) > 0 && (layout.splitTree?.leaves.count ?? 0) < maxTerminalLeaves }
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
    public var waitingApprovalCount: Int { sessions.filter { $0.aiActivityState.isWaitingApproval }.count }

    // MARK: - Unified Session Registration

    @discardableResult
    public func registerSession(
        _ session: MobileTerminalSessionController, select: Bool = true, presentWorkspace: Bool = false
    ) -> Bool {
        if sessions.contains(where: { $0.id == session.id }) {
            if select { _ = selectSession(session.id) }
            if presentWorkspace { isPresentingWorkspace = true }
            return false
        }
        wireSession(session); sessions.append(session)
        if layout.splitTree == nil {
            updateLayout { $0.splitTree = TerminalSplitTree(leaf: session.id); if presentWorkspace { $0.isPresenting = true } }
        } else {
            if select { _ = selectSession(session.id) }
            if presentWorkspace { isPresentingWorkspace = true }
        }
        return true
    }

    public func registerSessions(
        _ newSessions: [MobileTerminalSessionController], selecting selectedID: UUID? = nil, presentWorkspace: Bool = false
    ) {
        for session in newSessions { _ = registerSession(session, select: false) }
        if let selectedID { _ = selectSession(selectedID) }
        if presentWorkspace, !sessions.isEmpty { isPresentingWorkspace = true }
    }

    // MARK: - Unified Tree Selection, Focus & Split Operations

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

    /// Dual-terminal UI entry ("置于右侧分屏"): offered only for tabs not already in the active terminal split.
    public func canOpenInRightSplit(_ sessionID: UUID) -> Bool {
        guard maxTerminalLeaves >= 2,
              session(for: sessionID) != nil,
              sessionID != activeSession?.id else { return false }
        if layout.companionPane == nil, splitLeafIDs.contains(sessionID) {
            return false
        }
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
        before: Bool = false, makeSession: () -> MobileTerminalSessionController
    ) -> MobileTerminalSessionController? {
        guard let tree = layout.splitTree, tree.leaves.count < maxTerminalLeaves,
              let resolvedTargetID = targetLeafID ?? tree.focused ?? tree.leaves.first,
              tree.leaves.contains(resolvedTargetID), session(for: resolvedTargetID) != nil else { return nil }
        let newSession = makeSession()
        guard !sessions.contains(where: { $0.id == newSession.id }), !tree.leaves.contains(newSession.id) else { return nil }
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
    public func setCompactWidth(_ compact: Bool) { updateLayout { $0.isCompactWidth = compact } }
    public func updateWorkspaceViewport(size: CGSize, isCompactWidth: Bool) {
        let sanitized = CGSize(width: size.width.isFinite ? max(0, size.width) : 0, height: size.height.isFinite ? max(0, size.height) : 0)
        updateLayout { $0.viewportSize = sanitized; $0.isCompactWidth = isCompactWidth }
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

    public func dispatchBroadcastInput(_ data: Data, from sender: MobileTerminalSessionController) {
        guard !data.isEmpty else { return }
        for target in broadcastTargets(from: sender) { deliverInput(target, data) }
    }

    // MARK: - Session Lifecycle

    public func openSessionForHost(
        _ hostID: UUID, resolvedTarget: FleetStore.ConnectionTarget?,
        presentImmediately: Bool = true, forceNewSession: Bool = false
    ) -> Bool {
        if !forceNewSession, let existing = sessions.first(where: { $0.serverID == hostID }) {
            recordRecentHost(hostID); _ = selectSession(existing.id)
            if presentImmediately { isPresentingWorkspace = true }
            return true
        }
        guard let target = resolvedTarget else { return false }
        recordRecentHost(hostID)
        let session = MobileTerminalSessionController(
            title: target.title, subtitle: target.subtitle, serverID: hostID,
            target: target.connectionTarget, credentialSource: target.credentialSource,
            appearanceStore: appearanceStore
        )
        _ = registerSession(session, select: true, presentWorkspace: presentImmediately)
        let record: PersistentPTYSessionRecord? = if let nodeID = target.connectionTarget.persistentPeerID, !forceNewSession {
            PersistentPTYSessionStore.shared.activeRecords().first { rec in
                rec.hostID == hostID && rec.nodeID == nodeID && !rec.ptySessionID.isEmpty
                    && !sessions.contains(where: { $0.ptySessionID == rec.ptySessionID })
            }
        } else { nil }
        session.start(resuming: record, source: record == nil ? .foreground : .background)
        notifyLifecycleChanged()
        return true
    }

    public func openCustomSession(
        title: String, subtitle: String, serverID: UUID?, target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil, presentImmediately: Bool = true
    ) {
        if let serverID { recordRecentHost(serverID) }
        let session = MobileTerminalSessionController(
            title: title, subtitle: subtitle, serverID: serverID, target: target,
            credentialSource: credentialSource, appearanceStore: appearanceStore
        )
        _ = registerSession(session, select: true, presentWorkspace: presentImmediately)
        session.start(); notifyLifecycleChanged()
    }

    @discardableResult
    public func duplicateSessionIntoSplit(
        _ source: MobileTerminalSessionController, axis: TerminalSplitTree.Axis = .horizontal
    ) -> MobileTerminalSessionController? {
        guard sessions.contains(where: { $0.id == source.id }) else { return nil }
        if layout.splitTree == nil { updateLayout { $0.splitTree = TerminalSplitTree(leaf: source.id) } }
        guard let targetID = layout.splitTree?.leaves.contains(source.id) == true ? source.id : selectedSessionID,
              let dup = splitNewSession(from: targetID, axis: axis, makeSession: {
                  MobileTerminalSessionController(
                      title: "\(source.title) #2", subtitle: source.subtitle, serverID: source.serverID,
                      target: source.target, credentialSource: source.credentialSource,
                      appearanceStore: appearanceStore
                  )
              }) else { return nil }
        dup.start(); notifyLifecycleChanged()
        return dup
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

    @discardableResult
    public func reattachPersistedPTY(
        _ record: PersistentPTYSessionRecord, resolvedTarget: FleetStore.ConnectionTarget?, presentImmediately: Bool = true
    ) -> Bool {
        guard !record.ptySessionID.isEmpty, let nodeID = record.nodeID, !nodeID.isEmpty else { return false }
        if let existing = sessions.first(where: { $0.ptySessionID == record.ptySessionID }) {
            guard existing.target.persistentPeerID == nodeID else { return false }
            _ = selectSession(existing.id)
            if presentImmediately { isPresentingWorkspace = true }
            return true
        }
        guard let target = resolvedTarget, target.connectionTarget.persistentPeerID == nodeID else { return false }
        if let hostID = record.hostID { recordRecentHost(hostID) }
        let session = MobileTerminalSessionController(
            title: record.title.isEmpty ? target.title : record.title, subtitle: target.subtitle,
            serverID: record.hostID, target: target.connectionTarget, credentialSource: target.credentialSource,
            appearanceStore: appearanceStore
        )
        _ = registerSession(session, select: true, presentWorkspace: presentImmediately)
        session.start(resuming: record, source: .background); notifyLifecycleChanged()
        return true
    }

    public func selectSessionByNumber(_ oneBasedIndex: Int) {
        let idx = oneBasedIndex - 1
        guard idx >= 0, idx < sessions.count else { return }
        _ = selectSession(sessions[idx].id)
    }

    public func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let closed = sessions[idx]
        let previousActiveID = activeSession?.id
        let previousHadResponder = (activeSession?.terminalView.isFirstResponder == true) || closed.terminalView.isFirstResponder
        closed.stop(); sessions.remove(at: idx)
        updateLayout(previousActiveID: previousActiveID, previousHadResponder: previousHadResponder) { next in
            if var tree = next.splitTree, tree.leaves.contains(id) {
                tree.remove(id)
                if tree.root != nil { next.splitTree = tree }
                else if let fallback = sessions.last { next.splitTree = TerminalSplitTree(leaf: fallback.id) }
                else { next.splitTree = nil }
            } else if sessions.isEmpty { next.splitTree = nil }
            if sessions.isEmpty { next.companionPane = nil; next.isPresenting = false }
        }
        notifyLifecycleChanged()
    }

    private func wireSession(_ session: MobileTerminalSessionController) {
        precondition(session.appearanceStore === appearanceStore, "Registered session must share TerminalStore.appearanceStore")
        session.onShortcutAction = { [weak self, weak session] action in
            guard let self else { return }
            switch action {
            case .newTab: self.onRequestNewSessionSheet?()
            case .closeTab: guard let sid = session?.id else { return }; self.closeSession(id: sid)
            case .selectTab(let index): self.selectSessionByNumber(index)
            case .toggleSplitPane: self.toggleSplitModeOnRegularWidth()
            case .toggleSearch, .openTextSnapshot, .openSnippets: break
            }
        }
        session.onBroadcastInputData = { [weak self] sender, data in self?.dispatchBroadcastInput(data, from: sender) }
        session.onPhaseOrActivityChanged = {
            MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
            MobileLifecycleCoordinator.shared.syncLiveActivity()
        }
    }

    private func notifyLifecycleChanged() {
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }

    private func collapsedSingleLeafTree() -> TerminalSplitTree? {
        if let focusedID = selectedSessionID { return TerminalSplitTree(leaf: focusedID) }
        return sessions.first.map { TerminalSplitTree(leaf: $0.id) }
    }
}

extension AirTTYConnectionTarget {
    var persistentPeerID: String? {
        guard peerService == .peer, let peerNodeID, !peerNodeID.isEmpty else { return nil }
        return peerNodeID
    }
}
