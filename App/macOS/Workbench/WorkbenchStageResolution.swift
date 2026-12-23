import CoreGraphics
import Foundation
import SSHMonCore

extension WorkbenchBot {
    /// The Bot's active session supplies an initial choice. A window's own selection takes precedence.
    func sessionForDisplay(selected: UUID?) -> UUID? {
        if let selected, sessionIDs.contains(selected) { return selected }
        return activeSessionID
    }
}

/// Terminal rendered on the Workbench main stage.
/// For remote tabs (which may contain a split tree), `paneID` identifies the exact
/// displayed/focused split pane (`splitContainer.displaySession.id`) so rendering and
/// write-target capture always resolve down to the same pane.
enum WorkbenchStageTerminal: Equatable, Hashable, Sendable {
    case local(sessionID: UUID)
    case remote(tabID: UUID, paneID: UUID)

    /// Exact terminal session / pane ID that receives writes and focus.
    var terminalSessionID: UUID {
        switch self {
        case .local(let sessionID):
            return sessionID
        case .remote(_, let paneID):
            return paneID
        }
    }

    /// Owning root tab ID (equals `sessionID` for local sessions and `tabID` for remote tabs).
    var tabID: UUID {
        switch self {
        case .local(let sessionID):
            return sessionID
        case .remote(let tabID, _):
            return tabID
        }
    }

    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }
}

/// Single-source representation of what the Workbench main stage currently displays.
/// Both stage rendering (`WorkbenchRootView`) and terminal delivery (`WorkbenchM3Wiring`)
/// consume this exact value — zero duplicated conditionals, zero hidden fallbacks.
enum WorkbenchStageContent: Equatable, Hashable, Sendable {
    case empty
    case botConversation(botID: UUID)
    case botSplit(botID: UUID, terminal: WorkbenchStageTerminal)
    case botTerminal(botID: UUID, terminal: WorkbenchStageTerminal)
    case localTerminal(sessionID: UUID)
    case remoteTerminal(tabID: UUID, paneID: UUID)

    /// The displayed terminal on stage, or `nil` when no terminal is shown.
    var terminal: WorkbenchStageTerminal? {
        switch self {
        case .empty, .botConversation:
            return nil
        case .botSplit(_, let terminal), .botTerminal(_, let terminal):
            return terminal
        case .localTerminal(let sessionID):
            return .local(sessionID: sessionID)
        case .remoteTerminal(let tabID, let paneID):
            return .remote(tabID: tabID, paneID: paneID)
        }
    }

    /// Exact terminal session / pane ID displayed on stage, or `nil` when no terminal is shown.
    var terminalSessionID: UUID? {
        terminal?.terminalSessionID
    }

    /// Owning root tab ID displayed on stage, or `nil` when no terminal is shown.
    var displayedTabID: UUID? {
        terminal?.tabID
    }

    /// Active non-archived Bot ID when the stage shows a Bot, otherwise `nil`.
    var botID: UUID? {
        switch self {
        case .botConversation(let id), .botSplit(let id, _), .botTerminal(let id, _):
            return id
        case .empty, .localTerminal, .remoteTerminal:
            return nil
        }
    }

    /// Local terminal session ID when the stage currently displays a local terminal.
    var localSessionID: UUID? {
        guard case .local(let sessionID) = terminal else { return nil }
        return sessionID
    }

    /// Remote root tab ID when the stage currently displays a remote terminal.
    var remoteTabID: UUID? {
        guard case .remote(let tabID, _) = terminal else { return nil }
        return tabID
    }

    /// Remote displayed split pane ID when the stage currently displays a remote terminal.
    var remotePaneID: UUID? {
        guard case .remote(_, let paneID) = terminal else { return nil }
        return paneID
    }

    /// True when the Bot conversation column is visible on stage (`.botConversation` or `.botSplit`).
    var isShowingBotConversation: Bool {
        switch self {
        case .botConversation, .botSplit:
            return true
        case .empty, .botTerminal, .localTerminal, .remoteTerminal:
            return false
        }
    }
}

/// Stable accessibility identifiers exposed by the Workbench stage so UI tests and VoiceOver
/// can verify the exact rendered terminal identity.
enum WorkbenchStageAccessibility {
    static let terminalIdentifierPrefix = "workbench.stage.terminal."
    static let emptyStageIdentifier = "workbench.stage.empty"
    static let botConversationIdentifierPrefix = "workbench.stage.botConversation."

    static func terminalIdentifier(for sessionID: UUID) -> String {
        "\(terminalIdentifierPrefix)\(sessionID.uuidString)"
    }

    static func botConversationIdentifier(for botID: UUID) -> String {
        "\(botConversationIdentifierPrefix)\(botID.uuidString)"
    }

    static func terminalSessionID(fromIdentifier identifier: String) -> UUID? {
        guard identifier.hasPrefix(terminalIdentifierPrefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(terminalIdentifierPrefix.count)))
    }
}

/// Pure, side-effect-free resolver computing the single authoritative `WorkbenchStageContent`
/// from window state, Bot registry, live local/remote terminal registries, and stage width.
enum WorkbenchStageResolution {
    static let minimumBotSplitStageWidth: CGFloat = 860

    struct RemoteTabDescriptor: Equatable, Hashable, Sendable {
        let tabID: UUID
        let serverID: UUID
        let allServerIDs: Set<UUID>
        let paneIDs: Set<UUID>
        let displayedPaneID: UUID

        init(
            tabID: UUID,
            serverID: UUID,
            allServerIDs: Set<UUID>? = nil,
            paneIDs: Set<UUID>? = nil,
            displayedPaneID: UUID? = nil
        ) {
            self.tabID = tabID
            self.serverID = serverID
            self.allServerIDs = allServerIDs ?? [serverID]
            let resolvedPane = displayedPaneID ?? tabID
            var panes = paneIDs ?? [tabID]
            panes.insert(tabID)
            panes.insert(resolvedPane)
            self.paneIDs = panes
            self.displayedPaneID = resolvedPane
        }

        @MainActor
        init(session: SSHTerminalSession) {
            let container = session.splitContainer
            let displayed = container.displaySession.id
            var panes = Set(container.leafIDs)
            panes.insert(session.id)
            panes.insert(displayed)
            self.tabID = session.id
            self.serverID = session.server.id
            self.allServerIDs = container.allServerIDs
            self.paneIDs = panes
            self.displayedPaneID = displayed
        }
    }

    /// Returns true only when stage width has been measured (`> 0`) and meets the split threshold.
    static func canSplitBotStage(stageWidth: CGFloat) -> Bool {
        stageWidth.isFinite && stageWidth >= minimumBotSplitStageWidth
    }

    /// Session IDs currently owned by any non-archived Bot (excluded from standalone terminal stage).
    static func botOwnedSessionIDs(from bots: [WorkbenchBot]) -> Set<UUID> {
        var ids = Set<UUID>()
        for bot in bots where !bot.status.isArchived {
            for sid in bot.sessionIDs { ids.insert(sid) }
            for link in bot.terminalLinks { ids.insert(link.sessionID) }
        }
        return ids
    }

    /// Single shared predicate used by both `resolve(...)` and tab-close / node-switch fallbacks:
    /// a session can be shown as a standalone terminal iff no non-archived Bot owns it.
    static func isStandaloneSession(
        _ sessionID: UUID,
        botOwnedSessionIDs: Set<UUID>
    ) -> Bool {
        !botOwnedSessionIDs.contains(sessionID)
    }

    /// Picks the latest standalone session ID from `orderedSessionIDs` using the same predicate
    /// as `resolve(...)`, or `nil` when none qualify.
    static func fallbackStandaloneSessionID(
        from orderedSessionIDs: [UUID],
        botOwnedSessionIDs: Set<UUID>
    ) -> UUID? {
        orderedSessionIDs.last { isStandaloneSession($0, botOwnedSessionIDs: botOwnedSessionIDs) }
    }

    /// Pure value-typed stage resolution (zero mutations, zero fallbacks).
    static func resolve(
        selectedBotID: UUID?,
        botStageMode: WorkbenchBotStageMode,
        botSplitTerminalVisible: Bool,
        selectedNodeID: UUID,
        selectedSessionID: UUID?,
        stageWidth: CGFloat,
        bots: [WorkbenchBot],
        localSessionIDs: Set<UUID>,
        remoteTabs: [RemoteTabDescriptor],
        validRemoteHostIDs: Set<UUID>
    ) -> WorkbenchStageContent {
        let displayableRemoteTabs = remoteTabs.filter { validRemoteHostIDs.contains($0.serverID) }

        if let selectedBotID {
            guard let bot = bots.first(where: { $0.id == selectedBotID && !$0.status.isArchived }) else {
                return .empty
            }
            switch botStageMode {
            case .conversation:
                if botSplitTerminalVisible,
                   canSplitBotStage(stageWidth: stageWidth),
                   let splitSessionID = bot.sessionForDisplay(selected: selectedSessionID),
                   bot.sessionIDs.contains(splitSessionID),
                   let terminal = resolveTerminal(
                       for: splitSessionID,
                       localSessionIDs: localSessionIDs,
                       remoteTabs: displayableRemoteTabs
                   ) {
                    return .botSplit(botID: bot.id, terminal: terminal)
                }
                return .botConversation(botID: bot.id)

            case .terminal(let sessionID):
                if bot.sessionIDs.contains(sessionID),
                   let terminal = resolveTerminal(
                       for: sessionID,
                       localSessionIDs: localSessionIDs,
                       remoteTabs: displayableRemoteTabs
                   ) {
                    return .botTerminal(botID: bot.id, terminal: terminal)
                }
                return .botConversation(botID: bot.id)
            }
        }

        guard let selectedID = selectedSessionID else {
            return .empty
        }
        let owned = botOwnedSessionIDs(from: bots)
        guard isStandaloneSession(selectedID, botOwnedSessionIDs: owned) else {
            return .empty
        }

        if selectedNodeID == WorkbenchNodeItem.localMacNodeID {
            return localSessionIDs.contains(selectedID) ? .localTerminal(sessionID: selectedID) : .empty
        }

        guard validRemoteHostIDs.contains(selectedNodeID),
              let match = displayableRemoteTabs.first(where: { tab in
                  (tab.tabID == selectedID || tab.paneIDs.contains(selectedID))
                      && (tab.serverID == selectedNodeID || tab.allServerIDs.contains(selectedNodeID))
                      && isStandaloneSession(tab.tabID, botOwnedSessionIDs: owned)
              }) else {
            return .empty
        }
        return .remoteTerminal(tabID: match.tabID, paneID: match.displayedPaneID)
    }

    /// Authoritative `@MainActor` overload that reads `state.stageWidth` directly.
    @MainActor
    static func resolve(
        state: WorkbenchState,
        bots: WorkbenchBotStore,
        remoteTabs: [SSHTerminalSession],
        validRemoteHostIDs: Set<UUID>
    ) -> WorkbenchStageContent {
        _ = state.app.localPTYRevision
        let liveLocalIDs = Set(state.app.localSessions.map(\.id)).intersection(state.app.localPTYSessions.keys)
        let descriptors = remoteTabs.compactMap { tab -> RemoteTabDescriptor? in
            guard validRemoteHostIDs.contains(tab.server.id) else { return nil }
            return RemoteTabDescriptor(session: tab)
        }
        return resolve(
            selectedBotID: state.selectedBotID,
            botStageMode: state.botStageMode,
            botSplitTerminalVisible: state.botSplitTerminalVisible,
            selectedNodeID: state.selectedNodeID,
            selectedSessionID: state.selectedSessionID,
            stageWidth: state.stageWidth,
            bots: bots.bots,
            localSessionIDs: liveLocalIDs,
            remoteTabs: descriptors,
            validRemoteHostIDs: validRemoteHostIDs
        )
    }

    private static func resolveTerminal(
        for sessionID: UUID,
        localSessionIDs: Set<UUID>,
        remoteTabs: [RemoteTabDescriptor]
    ) -> WorkbenchStageTerminal? {
        if let tab = remoteTabs.first(where: { $0.tabID == sessionID || $0.paneIDs.contains(sessionID) }) {
            return .remote(tabID: tab.tabID, paneID: tab.displayedPaneID)
        }
        if localSessionIDs.contains(sessionID) {
            return .local(sessionID: sessionID)
        }
        return nil
    }
}
