import CoreGraphics
import Foundation
import SSHMonCore

extension WorkbenchBot {
    /// The Bot's active session supplies an initial choice. A window's own selection takes precedence.
    func sessionForDisplay(selected: TerminalTabID?) -> TerminalTabID? {
        if let selected, sessionIDs.contains(selected) { return selected }
        return activeSessionID
    }
}

/// Terminal rendered on the Workbench main stage.
/// A tab may contain a split tree, so `paneID` identifies the exact displayed/focused
/// split pane (`displaySession.id`) and rendering and write-target capture always
/// resolve down to the same pane. A tab's identity never names one of its panes.
enum WorkbenchStageTerminal: Equatable, Hashable, Sendable {
    case local(tabID: TerminalTabID, paneID: TerminalPaneID)
    case remote(tabID: TerminalTabID, paneID: TerminalPaneID)

    /// Exact terminal session / pane ID that receives writes and focus.
    var terminalSessionID: TerminalPaneID {
        switch self {
        case .local(_, let paneID), .remote(_, let paneID):
            return paneID
        }
    }

    /// Owning root tab ID.
    var tabID: TerminalTabID {
        switch self {
        case .local(let tabID, _), .remote(let tabID, _):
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
    case localTerminal(tabID: TerminalTabID, paneID: TerminalPaneID)
    case remoteTerminal(tabID: TerminalTabID, paneID: TerminalPaneID)

    /// Standalone terminal when the stage shows a top-level local or remote terminal tab.
    var standaloneTerminal: WorkbenchStageTerminal? {
        switch self {
        case .localTerminal(let tabID, let paneID):
            return .local(tabID: tabID, paneID: paneID)
        case .remoteTerminal(let tabID, let paneID):
            return .remote(tabID: tabID, paneID: paneID)
        case .empty, .botConversation, .botSplit, .botTerminal:
            return nil
        }
    }

    /// The displayed terminal on stage, or `nil` when no terminal is shown.
    var terminal: WorkbenchStageTerminal? {
        switch self {
        case .empty, .botConversation:
            return nil
        case .botSplit(_, let terminal), .botTerminal(_, let terminal):
            return terminal
        case .localTerminal(let tabID, let paneID):
            return .local(tabID: tabID, paneID: paneID)
        case .remoteTerminal(let tabID, let paneID):
            return .remote(tabID: tabID, paneID: paneID)
        }
    }

    /// Exact terminal session / pane ID displayed on stage, or `nil` when no terminal is shown.
    var terminalSessionID: TerminalPaneID? {
        terminal?.terminalSessionID
    }

    /// Owning root tab ID displayed on stage, or `nil` when no terminal is shown.
    var displayedTabID: TerminalTabID? {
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

    /// Local tab ID when the stage currently displays a local terminal.
    var localTabID: TerminalTabID? {
        guard case .local(let tabID, _) = terminal else { return nil }
        return tabID
    }

    /// Remote root tab ID when the stage currently displays a remote terminal.
    var remoteTabID: TerminalTabID? {
        guard case .remote(let tabID, _) = terminal else { return nil }
        return tabID
    }

    /// Remote displayed split pane ID when the stage currently displays a remote terminal.
    var remotePaneID: TerminalPaneID? {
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

    static func terminalIdentifier(for sessionID: TerminalPaneID) -> String {
        "\(terminalIdentifierPrefix)\(sessionID.uuidString)"
    }

    static func botConversationIdentifier(for botID: UUID) -> String {
        "\(botConversationIdentifierPrefix)\(botID.uuidString)"
    }

    /// Accessibility identifiers are strings: the pane is read back at this boundary.
    static func terminalSessionID(fromIdentifier identifier: String) -> TerminalPaneID? {
        guard identifier.hasPrefix(terminalIdentifierPrefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(terminalIdentifierPrefix.count))).map(TerminalPaneID.init)
    }
}

/// Pure, side-effect-free resolver computing the single authoritative `WorkbenchStageContent`
/// from window state, Bot registry, live local/remote terminal registries, and stage width.
/// `localTabs` maps each live local tab to the pane it displays.
enum WorkbenchStageResolution {
    static let minimumBotSplitStageWidth: CGFloat = 860

    /// A remote tab named by its own identity, with the pane it displays.
    struct RemoteTabDescriptor: Equatable, Hashable, Sendable {
        let tabID: TerminalTabID
        let serverID: UUID
        let allServerIDs: Set<UUID>
        let displayedPaneID: TerminalPaneID

        @MainActor
        init(session: SSHTerminalSession) {
            let container = session.splitContainer
            self.tabID = container.id
            self.serverID = session.server.id
            self.allServerIDs = container.allServerIDs
            self.displayedPaneID = container.displaySession.id
        }
    }

    /// Returns true only when stage width has been measured (`> 0`) and meets the split threshold.
    static func canSplitBotStage(stageWidth: CGFloat) -> Bool {
        stageWidth.isFinite && stageWidth >= minimumBotSplitStageWidth
    }

    /// Session IDs currently owned by any non-archived Bot (excluded from standalone terminal stage).
    static func botOwnedSessionIDs(from bots: [WorkbenchBot]) -> Set<TerminalTabID> {
        var ids = Set<TerminalTabID>()
        for bot in bots where !bot.status.isArchived {
            for sid in bot.sessionIDs { ids.insert(sid) }
            for link in bot.terminalLinks { ids.insert(link.sessionID) }
        }
        return ids
    }

    /// Single shared predicate used by both `resolve(...)` and tab-close / node-switch fallbacks:
    /// a session can be shown as a standalone terminal iff no non-archived Bot owns it.
    static func isStandaloneSession(
        _ sessionID: TerminalTabID,
        botOwnedSessionIDs: Set<TerminalTabID>
    ) -> Bool {
        !botOwnedSessionIDs.contains(sessionID)
    }

    /// Picks the latest standalone session ID from `orderedSessionIDs` using the same predicate
    /// as `resolve(...)`, or `nil` when none qualify.
    static func fallbackStandaloneSessionID(
        from orderedSessionIDs: [TerminalTabID],
        botOwnedSessionIDs: Set<TerminalTabID>
    ) -> TerminalTabID? {
        orderedSessionIDs.last { isStandaloneSession($0, botOwnedSessionIDs: botOwnedSessionIDs) }
    }

    /// Pure value-typed stage resolution (zero mutations, zero fallbacks).
    static func resolve(
        selectedBotID: UUID?,
        botStageMode: WorkbenchBotStageMode,
        botSplitTerminalVisible: Bool,
        selectedNodeID: UUID,
        selectedSessionID: TerminalTabID?,
        stageWidth: CGFloat,
        bots: [WorkbenchBot],
        localTabs: [TerminalTabID: TerminalPaneID],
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
                       localTabs: localTabs,
                       remoteTabs: displayableRemoteTabs
                   ) {
                    return .botSplit(botID: bot.id, terminal: terminal)
                }
                return .botConversation(botID: bot.id)

            case .terminal(let sessionID):
                if bot.sessionIDs.contains(sessionID),
                   let terminal = resolveTerminal(
                       for: sessionID,
                       localTabs: localTabs,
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
            return localTabs[selectedID].map { .localTerminal(tabID: selectedID, paneID: $0) } ?? .empty
        }

        guard validRemoteHostIDs.contains(selectedNodeID),
              let match = displayableRemoteTabs.first(where: { tab in
                  tab.tabID == selectedID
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
        var liveLocalTabs = [TerminalTabID: TerminalPaneID]()
        for item in state.app.localSessions {
            liveLocalTabs[item.id] = state.app.localTabs[item.id]?.displaySession.id
        }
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
            localTabs: liveLocalTabs,
            remoteTabs: descriptors,
            validRemoteHostIDs: validRemoteHostIDs
        )
    }

    private static func resolveTerminal(
        for tabID: TerminalTabID,
        localTabs: [TerminalTabID: TerminalPaneID],
        remoteTabs: [RemoteTabDescriptor]
    ) -> WorkbenchStageTerminal? {
        if let tab = remoteTabs.first(where: { $0.tabID == tabID }) {
            return .remote(tabID: tab.tabID, paneID: tab.displayedPaneID)
        }
        if let paneID = localTabs[tabID] {
            return .local(tabID: tabID, paneID: paneID)
        }
        return nil
    }
}
