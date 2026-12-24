import Foundation
import Observation
import OSLog
import SSHMonCore
import SwiftTerm
import UIKit

/// An iOS terminal session is one tab and its only pane, so the split layout names
/// sessions by their UUID.
public typealias MobileSplitTree = TerminalSplitLayout<UUID>

@Observable
@MainActor
public final class TerminalStore: MobileTerminalSessionWorkspaceDelegate {
    private static let logger = Logger(subsystem: "com.airtty", category: "terminal-store")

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

    struct WorkspaceLayout: Equatable {
        var splitTree: MobileSplitTree?
        var companionPane: CompanionPaneKind?
        var companionFraction: Double = 0.50
        var isCompactWidth = false
        var viewportSize: CGSize = .zero
        var isPresenting = false
    }

    public static var defaultMaxTerminalLeaves: Int {
        UIDevice.current.userInterfaceIdiom == .pad ? MobileSplitTree.maxLeaves : 2
    }

    public let snippets: TerminalSnippetStore
    public let appearanceStore: TerminalAppearanceStore
    public let windowRenderProvider: any MobileWindowRenderThreadProviding
    public let checkpoints: TerminalCheckpointStore
    public let layoutStore: TerminalWorkspaceLayoutStore
    public let maxTerminalLeaves: Int

    public internal(set) var sessions: [MobileTerminalSessionController] = []
    public internal(set) var recentHostIDs: [UUID] = []
    var directory = TerminalDirectorySources()

    var layout = WorkspaceLayout()
    var broadcastAuthorizedPanes: Set<UUID>?
    var trustContext: MobileTerminalTrustContext?
    @ObservationIgnored var layoutHintsBySessionID: [UUID: TerminalWorkspaceLayoutSnapshot.SessionHint] = [:]
    @ObservationIgnored var isRestoringWorkspace = false
    @ObservationIgnored var isRevokingAccount = false

    /// Callback invoked when `⌘T` is pressed on an external keyboard so the workspace presents `NewTerminalSessionSheet`.
    @ObservationIgnored public var onRequestNewSessionSheet: (@MainActor () -> Void)?
    /// Callback invoked when `⌘W` is pressed on an external keyboard so the workspace runs target-bound confirmation.
    @ObservationIgnored public var onRequestCloseSession: (@MainActor (UUID) -> Void)?
    /// Host callback invoked synchronously when the active session changes so the workspace host coordinates first responder.
    @ObservationIgnored public var onActiveSessionHandoff: (@MainActor (_ previousHadFirstResponder: Bool, _ nextSession: MobileTerminalSessionController?) -> Void)?

    @ObservationIgnored let connectionServiceProvider: @MainActor () throws -> any ConnectionService
    @ObservationIgnored let hostViewFactory: @MainActor (any MobileWindowRenderThreadProviding) -> any MobileTerminalHostView
    @ObservationIgnored let platformAdapter: any MobileTerminalPlatformAdapting
    @ObservationIgnored let targetResolver: @MainActor (UUID?, String?) -> FleetStore.ConnectionTarget?
    @ObservationIgnored let peerListProvider: @MainActor () -> [MeshPeerRuntimeStatus]
    @ObservationIgnored let deliverBroadcastInput: @MainActor (MobileTerminalSessionController, TerminalInput) -> Void

    public init(
        appearanceStore: TerminalAppearanceStore,
        windowRenderProvider: any MobileWindowRenderThreadProviding,
        checkpoints: TerminalCheckpointStore,
        layoutStore: TerminalWorkspaceLayoutStore,
        maxTerminalLeaves: Int = TerminalStore.defaultMaxTerminalLeaves,
        connectionServiceProvider: (@MainActor () throws -> any ConnectionService)? = nil,
        hostViewFactory: @escaping @MainActor (any MobileWindowRenderThreadProviding) -> any MobileTerminalHostView = {
            MobileTerminalView(frame: .zero, windowRenderProvider: $0)
        },
        platformAdapter: any MobileTerminalPlatformAdapting = LiveMobileTerminalPlatformAdapter(),
        targetResolver: @escaping @MainActor (UUID?, String?) -> FleetStore.ConnectionTarget? = { _, _ in nil },
        peerListProvider: @escaping @MainActor () -> [MeshPeerRuntimeStatus] = { [] },
        deliverBroadcastInput: @escaping @MainActor (MobileTerminalSessionController, TerminalInput) -> Void = { $0.send($1) }
    ) {
        self.appearanceStore = appearanceStore
        self.snippets = TerminalSnippetStore(defaults: appearanceStore.defaults)
        self.windowRenderProvider = windowRenderProvider
        self.checkpoints = checkpoints
        self.layoutStore = layoutStore
        self.maxTerminalLeaves = min(MobileSplitTree.maxLeaves, max(1, maxTerminalLeaves))
        self.connectionServiceProvider = connectionServiceProvider ?? { try MobileBridgeClient.connectionClient() }
        self.hostViewFactory = hostViewFactory
        self.platformAdapter = platformAdapter
        self.targetResolver = targetResolver
        self.peerListProvider = peerListProvider
        self.deliverBroadcastInput = deliverBroadcastInput
        if let raw = appearanceStore.defaults.array(forKey: "ios.terminal.recentHosts.v1") as? [String] {
            recentHostIDs = raw.compactMap(UUID.init(uuidString:))
        }
    }

    public var verifiedAccountID: String? { trustContext?.accountID }

    public var waitingApprovalCount: Int {
        sessions.filter { !$0.state.isHistoryOnly && ($0.state.activity == .waitingApproval || $0.state.approvalHint != nil) }.count
    }

    public func session(for id: UUID) -> MobileTerminalSessionController? {
        sessions.first(where: { $0.id == id })
    }

    func recordRecentHost(_ hostID: UUID) {
        recentHostIDs.removeAll { $0 == hostID }
        recentHostIDs.insert(hostID, at: 0)
        if recentHostIDs.count > 5 { recentHostIDs = Array(recentHostIDs.prefix(5)) }
        appearanceStore.defaults.set(recentHostIDs.map(\.uuidString), forKey: "ios.terminal.recentHosts.v1")
    }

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
        wireSession(session)
        sessions.append(session)
        recordLayoutHint(for: session)
        if layout.splitTree == nil {
            updateLayout { $0.splitTree = MobileSplitTree(leaf: session.id); if presentWorkspace { $0.isPresenting = true } }
        } else {
            if select { _ = selectSession(session.id) }
            if presentWorkspace { isPresentingWorkspace = true }
            persistWorkspaceLayoutIfVerified()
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

    // MARK: - Session Creation (Never Auto-Resumes Old Records)

    public func openSessionForHost(
        _ hostID: UUID, resolvedTarget: FleetStore.ConnectionTarget?,
        presentImmediately: Bool = true, forceNewSession: Bool = false
    ) -> Bool {
        if !forceNewSession, let existing = sessions.first(where: { $0.serverID == hostID && !$0.state.isHistoryOnly }) {
            recordRecentHost(hostID); _ = selectSession(existing.id)
            if presentImmediately { isPresentingWorkspace = true }
            return true
        }
        guard let target = resolvedTarget,
              let session = makeLiveController(
                  title: target.title, subtitle: target.subtitle, serverID: hostID,
                  target: target.connectionTarget, credentialSource: target.credentialSource,
                  opening: .new, requestSource: .foreground
              ) else { return false }
        recordRecentHost(hostID)
        _ = registerSession(session, select: true, presentWorkspace: presentImmediately)
        session.start()
        notifyLifecycleChanged()
        return true
    }

    public func openCustomSession(
        title: String, subtitle: String, serverID: UUID?, target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil, presentImmediately: Bool = true
    ) {
        if let serverID { recordRecentHost(serverID) }
        guard let session = makeLiveController(
            title: title, subtitle: subtitle, serverID: serverID,
            target: target, credentialSource: credentialSource,
            opening: .new, requestSource: .foreground
        ) else { return }
        _ = registerSession(session, select: true, presentWorkspace: presentImmediately)
        session.start()
        notifyLifecycleChanged()
    }

    @discardableResult
    public func duplicateSessionIntoSplit(
        _ source: MobileTerminalSessionController, axis: MobileSplitTree.Axis = .horizontal
    ) -> MobileTerminalSessionController? {
        guard sessions.contains(where: { $0.id == source.id }) else { return nil }
        if layout.splitTree == nil { updateLayout { $0.splitTree = MobileSplitTree(leaf: source.id) } }
        guard let targetID = layout.splitTree?.leaves.contains(source.id) == true ? source.id : selectedSessionID,
              let dup = splitNewSession(from: targetID, axis: axis, makeSession: {
                  self.makeLiveController(
                      title: "\(source.title) #2", subtitle: source.subtitle, serverID: source.serverID,
                      target: source.target, credentialSource: source.credentialSource,
                      opening: .new, requestSource: .foreground
                  )
              }) else { return nil }
        dup.start(); notifyLifecycleChanged()
        return dup
    }

    // MARK: - MobileTerminalSessionWorkspaceDelegate

    public func session(_ session: MobileTerminalSessionController, didTriggerWorkspaceShortcut shortcut: MobileTerminalHostShortcut) {
        switch shortcut {
        case .newTab: onRequestNewSessionSheet?()
        case .closeTab: onRequestCloseSession?(session.id)
        case .selectTab(let index): selectSessionByNumber(index)
        case .splitRight: _ = duplicateSessionIntoSplit(session, axis: .horizontal)
        case .splitDown: _ = duplicateSessionIntoSplit(session, axis: .vertical)
        case .equalizeSplits: equalizeSplits()
        case .focusSplitNeighbor(let direction):
            let mapped: MobileSplitTree.Direction = switch direction {
            case .left: .left
            case .right: .right
            case .up: .up
            case .down: .down
            }
            _ = focusNeighbor(mapped)
        case .toggleSearch, .openTextSnapshot, .openSnippets, .searchNext, .searchPrevious,
             .copySelection, .pasteFromClipboard, .zoomIn, .zoomOut, .zoomReset, .clearScrollback:
            break
        }
    }

    public func session(_ session: MobileTerminalSessionController, didSendBroadcastInput input: TerminalInput) {
        dispatchBroadcastInput(input, from: session)
    }

    public func sessionDidChangeLifecycleOrActivity(_ session: MobileTerminalSessionController) {
        recordAttachment(of: session)
        recordLayoutHint(for: session)
        persistWorkspaceLayoutIfVerified()
        notifyLifecycleChanged()
    }

    // MARK: - Internal Helpers

    func makeLiveController(
        id: UUID = UUID(),
        title: String, subtitle: String, serverID: UUID?, target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?,
        restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening intent: AirTTYTerminalOpenIntent,
        requestSource: AirTTYPromptPresenter.Source
    ) -> MobileTerminalSessionController? {
        let service: any ConnectionService
        do {
            service = try connectionServiceProvider()
        } catch {
            Self.logger.error("ConnectionService unavailable, code \((error as NSError).code)")
            directory.error = "连接服务暂不可用，请稍后重试。"
            return nil
        }
        let hostView = hostViewFactory(windowRenderProvider)
        let checkpointing = trustContext?.checkpointContext(for: target, policy: .persist)
        return MobileTerminalSessionController(
            id: id, title: title, subtitle: subtitle, serverID: serverID,
            target: target, credentialSource: credentialSource,
            service: service, requestSource: requestSource,
            hostView: hostView, appearanceStore: appearanceStore,
            checkpoints: checkpoints, checkpointing: checkpointing,
            restoring: read, restorationMode: restorationMode, opening: intent,
            platformAdapter: platformAdapter
        )
    }

    func removeSessionFromWorkspace(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions[idx]
        let previousActiveID = activeSession?.id
        let previousHadResponder = (activeSession?.isHostFirstResponder == true) || removed.isHostFirstResponder
        removed.workspaceDelegate = nil
        directory.attachments[id] = nil
        sessions.remove(at: idx)
        updateLayout(previousActiveID: previousActiveID, previousHadResponder: previousHadResponder) { next in
            if var tree = next.splitTree, tree.leaves.contains(id) {
                tree.remove(id)
                if tree.root != nil { next.splitTree = tree }
                else if let fallback = sessions.last { next.splitTree = MobileSplitTree(leaf: fallback.id) }
                else { next.splitTree = nil }
            } else if sessions.isEmpty { next.splitTree = nil }
            if sessions.isEmpty { next.companionPane = nil; next.isPresenting = false }
        }
        notifyLifecycleChanged()
    }

    func clearAllSessionsForAccountRevocation() {
        for session in sessions {
            session.workspaceDelegate = nil
            session.revokeForLogout()
        }
        sessions.removeAll()
        broadcastAuthorizedPanes = nil
        layoutHintsBySessionID.removeAll()
        directory = TerminalDirectorySources()
        updateLayout(persist: false) { next in
            next.splitTree = nil
            next.companionPane = nil
            next.isPresenting = false
        }
        notifyLifecycleChanged()
    }

    func wireSession(_ session: MobileTerminalSessionController) {
        precondition(session.appearanceStore === appearanceStore, "Registered session must share TerminalStore.appearanceStore")
        session.workspaceDelegate = self
        recordAttachment(of: session)
    }

    private func recordAttachment(of session: MobileTerminalSessionController) {
        let previous = directory.attachments[session.id]
        let current = TerminalOpenTab.Attachment(observing: session.core, previous: previous)
        if current != previous { directory.attachments[session.id] = current }
    }

    func notifyLifecycleChanged() {
        MobileLifecycleCoordinator.shared.schedulePowerPolicyEvaluation()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }
}
