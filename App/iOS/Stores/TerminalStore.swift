import Foundation
import Observation
import SSHMonCore
import SwiftTerm

@Observable
@MainActor
public final class TerminalStore {
    public enum SplitWorkspaceMode: String, Codable, CaseIterable, Sendable {
        case single
        case sideBySideTerminals
        case telemetryAndTerminal
        case diffAndTerminal
        case sftpAndTerminal

        public var title: String {
            switch self {
            case .single: return "单屏终端"
            case .sideBySideTerminals: return "双终端分屏"
            case .telemetryAndTerminal: return "监控 + 终端"
            case .diffAndTerminal: return "Diff + 终端"
            case .sftpAndTerminal: return "文件 + 终端"
            }
        }

        public var iconName: String {
            switch self {
            case .single: return "rectangle"
            case .sideBySideTerminals: return "rectangle.split.2x1"
            case .telemetryAndTerminal: return "sidebar.left"
            case .diffAndTerminal: return "doc.text.magnifyingglass"
            case .sftpAndTerminal: return "folder"
            }
        }
    }

    public enum SplitPaneFocus: String, Sendable {
        case primary
        case secondary
    }

    public var sessions: [MobileTerminalSessionController] = []
    public var selectedSessionID: UUID?
    public var secondarySessionID: UUID?
    public var splitMode: SplitWorkspaceMode = .single
    public var focusedSplitPane: SplitPaneFocus = .primary
    public var splitFraction: Double = 0.50
    public var isBroadcastInputEnabled: Bool = false
    public var isPresentingWorkspace: Bool = false
    public private(set) var recentHostIDs: [UUID] = []

    /// Callback invoked when `⌘T` is pressed on an external keyboard so the workspace presents `NewTerminalSessionSheet`.
    @ObservationIgnored public var onRequestNewSessionSheet: (@MainActor () -> Void)?

    public init() {
        if let raw = UserDefaults.standard.array(forKey: "ios.terminal.recentHosts.v1") as? [String] {
            recentHostIDs = raw.compactMap(UUID.init(uuidString:))
        }
    }

    private func recordRecentHost(_ hostID: UUID) {
        recentHostIDs.removeAll { $0 == hostID }
        recentHostIDs.insert(hostID, at: 0)
        if recentHostIDs.count > 5 {
            recentHostIDs = Array(recentHostIDs.prefix(5))
        }
        UserDefaults.standard.set(recentHostIDs.map(\.uuidString), forKey: "ios.terminal.recentHosts.v1")
    }

    public var primarySession: MobileTerminalSessionController? {
        if let id = selectedSessionID, let found = sessions.first(where: { $0.id == id }) {
            return found
        }
        return sessions.last
    }

    public var secondarySession: MobileTerminalSessionController? {
        guard splitMode == .sideBySideTerminals else { return nil }
        if let secID = secondarySessionID,
           secID != primarySession?.id,
           let found = sessions.first(where: { $0.id == secID }) {
            return found
        }
        return sessions.first(where: { $0.id != primarySession?.id })
    }

    public var waitingApprovalCount: Int {
        sessions.filter { $0.aiActivityState.isWaitingApproval }.count
    }

    public func openSessionForHost(
        _ hostID: UUID,
        resolvedTarget: FleetStore.ConnectionTarget?,
        presentImmediately: Bool = true,
        forceNewSession: Bool = false
    ) -> Bool {
        if !forceNewSession, let existing = sessions.first(where: { $0.serverID == hostID }) {
            recordRecentHost(hostID)
            selectedSessionID = existing.id
            if presentImmediately {
                isPresentingWorkspace = true
            }
            return true
        }
        guard let target = resolvedTarget else {
            return false
        }
        recordRecentHost(hostID)
        let session = MobileTerminalSessionController(
            title: target.title,
            subtitle: target.subtitle,
            serverID: hostID,
            target: target.connectionTarget,
            credentialSource: target.credentialSource
        )
        wireSession(session)
        sessions.append(session)
        if splitMode == .sideBySideTerminals && focusedSplitPane == .secondary && sessions.count >= 2 {
            secondarySessionID = session.id
        } else {
            selectedSessionID = session.id
        }
        if presentImmediately {
            isPresentingWorkspace = true
        }
        let record: PersistentPTYSessionRecord? = if let nodeID = target.connectionTarget.persistentPeerID, !forceNewSession {
            PersistentPTYSessionStore.shared.activeRecords().first { record in
                record.hostID == hostID && record.nodeID == nodeID && !record.ptySessionID.isEmpty
                    && !sessions.contains(where: { $0.ptySessionID == record.ptySessionID })
            }
        } else {
            nil
        }
        session.start(resuming: record, source: record == nil ? .foreground : .background)
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
        return true
    }

    public func openCustomSession(
        title: String,
        subtitle: String,
        serverID: UUID?,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        presentImmediately: Bool = true
    ) {
        if let serverID { recordRecentHost(serverID) }
        let session = MobileTerminalSessionController(
            title: title,
            subtitle: subtitle,
            serverID: serverID,
            target: target,
            credentialSource: credentialSource
        )
        wireSession(session)
        sessions.append(session)
        if splitMode == .sideBySideTerminals && focusedSplitPane == .secondary && sessions.count >= 2 {
            secondarySessionID = session.id
        } else {
            selectedSessionID = session.id
        }
        if presentImmediately {
            isPresentingWorkspace = true
        }
        session.start()
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }

    /// Clones a second parallel session to the active server for iPad 2-up side-by-side split view.
    public func duplicateSessionIntoSplit(_ source: MobileTerminalSessionController) {
        let dup = MobileTerminalSessionController(
            title: "\(source.title) #2",
            subtitle: source.subtitle,
            serverID: source.serverID,
            target: source.target,
            credentialSource: source.credentialSource
        )
        wireSession(dup)
        sessions.append(dup)
        secondarySessionID = dup.id
        splitMode = .sideBySideTerminals
        focusedSplitPane = .secondary
        dup.start()
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }

    public func toggleSplitModeOnRegularWidth() {
        switch splitMode {
        case .single:
            if sessions.count >= 2 {
                if secondarySessionID == nil || secondarySessionID == selectedSessionID {
                    secondarySessionID = sessions.first(where: { $0.id != selectedSessionID })?.id
                }
                splitMode = .sideBySideTerminals
            } else if let primary = primarySession {
                if primary.serverID != nil {
                    splitMode = .telemetryAndTerminal
                } else {
                    duplicateSessionIntoSplit(primary)
                }
            }
        case .sideBySideTerminals:
            if primarySession?.serverID != nil {
                splitMode = .telemetryAndTerminal
            } else {
                splitMode = .single
            }
        case .telemetryAndTerminal:
            splitMode = .diffAndTerminal
        case .diffAndTerminal:
            splitMode = .sftpAndTerminal
        case .sftpAndTerminal:
            splitMode = .single
        }
    }

    /// Uses the recorded Go PTY identifier to replay a managed terminal after relaunch.
    @discardableResult
    public func reattachPersistedPTY(
        _ record: PersistentPTYSessionRecord,
        resolvedTarget: FleetStore.ConnectionTarget?,
        presentImmediately: Bool = true
    ) -> Bool {
        guard !record.ptySessionID.isEmpty, let nodeID = record.nodeID, !nodeID.isEmpty else { return false }
        if let existing = sessions.first(where: { $0.ptySessionID == record.ptySessionID }) {
            guard existing.target.persistentPeerID == nodeID else { return false }
            selectedSessionID = existing.id
            if presentImmediately { isPresentingWorkspace = true }
            return true
        }
        guard let target = resolvedTarget, target.connectionTarget.persistentPeerID == nodeID else { return false }
        if let hostID = record.hostID { recordRecentHost(hostID) }
        let session = MobileTerminalSessionController(
            title: record.title.isEmpty ? target.title : record.title,
            subtitle: target.subtitle,
            serverID: record.hostID,
            target: target.connectionTarget,
            credentialSource: target.credentialSource
        )
        wireSession(session)
        sessions.append(session)
        selectedSessionID = session.id
        if presentImmediately { isPresentingWorkspace = true }
        session.start(resuming: record, source: .background)
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
        return true
    }

    public func selectSessionByNumber(_ oneBasedIndex: Int) {
        let idx = oneBasedIndex - 1
        guard idx >= 0, idx < sessions.count else { return }
        let targetID = sessions[idx].id
        if splitMode == .sideBySideTerminals && focusedSplitPane == .secondary && targetID != selectedSessionID {
            secondarySessionID = targetID
        } else {
            selectedSessionID = targetID
        }
    }

    public func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let closed = sessions[idx]
        closed.stop()
        sessions.remove(at: idx)
        if selectedSessionID == id {
            selectedSessionID = sessions.last?.id
        }
        if secondarySessionID == id {
            secondarySessionID = sessions.first(where: { $0.id != selectedSessionID })?.id
        }
        if sessions.count < 2 && splitMode == .sideBySideTerminals {
            splitMode = .single
            isBroadcastInputEnabled = false
        }
        if sessions.isEmpty {
            splitMode = .single
            isBroadcastInputEnabled = false
            isPresentingWorkspace = false
        }
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }

    public func wireSession(_ session: MobileTerminalSessionController) {
        session.onFontSizePersisted = { [weak self, weak session] newSize in
            guard let self else { return }
            for item in self.sessions where item !== session {
                item.applySharedFontSize(newSize)
            }
        }
        session.onShortcutAction = { [weak self, weak session] action in
            guard let self else { return }
            switch action {
            case .newTab:
                self.onRequestNewSessionSheet?()
            case .closeTab:
                if let sid = session?.id ?? self.selectedSessionID {
                    self.closeSession(id: sid)
                }
            case .selectTab(let index):
                self.selectSessionByNumber(index)
            case .toggleSplitPane:
                self.toggleSplitModeOnRegularWidth()
            case .toggleSearch, .openTextSnapshot, .openSnippets:
                break
            }
        }
        session.onBroadcastInputData = { [weak self] sender, data in
            guard let self,
                  self.isBroadcastInputEnabled,
                  self.splitMode == .sideBySideTerminals else { return }
            let peers = [self.primarySession, self.secondarySession].compactMap { $0 }
            guard peers.contains(where: { $0 === sender }) else { return }
            for target in peers where target !== sender {
                target.sendData(data)
            }
        }
        session.onPhaseOrActivityChanged = {
            MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
            MobileLifecycleCoordinator.shared.syncLiveActivity()
        }
    }
}

extension AirTTYConnectionTarget {
    var persistentPeerID: String? {
        guard peerService == .peer, let peerNodeID, !peerNodeID.isEmpty else { return nil }
        return peerNodeID
    }
}
