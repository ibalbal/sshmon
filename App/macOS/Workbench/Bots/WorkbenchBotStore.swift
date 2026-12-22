import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Pure `@Observable` store coordinating first-class `WorkbenchBot`s in hybrid mode:
/// - Explicit `primaryNodeID` + `workingDirectory` with structured CLI `对话` turns via `BotCLIRunner`.
/// - Scoped child Metal PTY terminals (`terminalLinks`) synced back into the main `对话` thread.
/// - Per-Bot autonomy/quota policies, cached 5-engine CLI discovery, and atomic `0600` persistence.
@MainActor
@Observable
final class WorkbenchBotStore {
    typealias TerminalExcerptCapture = (command: String?, exitCode: Int?, excerpt: String)

    var bots: [WorkbenchBot] = []
    var globalDefaults: GlobalAutonomyDefaults = .lockedDefault
    var activeRunBotIDs: Set<UUID> = []
    var unreadConversationCounts: [UUID: Int] = [:]
    var discoveryByNode: [UUID: [DetectedAgentCLI]] = [:]
    var probingNodeIDs: Set<UUID> = []
    var lastError: String?

    @ObservationIgnored let persistence: WorkbenchBotPersistence?
    @ObservationIgnored let defaults: UserDefaults?
    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored let cliRunner: BotCLIRunner
    @ObservationIgnored var ipcClient: (any AutonomyIPCClientProtocol)?

    @ObservationIgnored var activeRunIDs: [UUID: UUID] = [:]
    @ObservationIgnored var activeRunTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var cancelledRunIDs: Set<UUID> = []
    @ObservationIgnored var lastSyncedSignatures: [UUID: String] = [:]

    /// Legacy/fallback callback invoked when a Bot needs a plain PTY session opened on `nodeID`.
    @ObservationIgnored var onEnsureSession: ((UUID, String?) -> UUID?)?
    /// Spawns a child Metal PTY session on `nodeID` with optional interactive CLI engine & shell command.
    @ObservationIgnored var onSpawnChildTerminal: ((_ nodeID: UUID, _ directory: String, _ engine: String?, _ command: String?) -> UUID?)?
    /// Legacy direct terminal instruction hook (strictly for explicit manual PTY actions, NEVER bare prose chat!).
    @ObservationIgnored var onDeliverInstruction: (@MainActor (UUID, String) async -> Bool)?
    /// Non-interactive remote SSH buffered shell executor for `BotCLIRunner.runRemoteTurn`.
    @ObservationIgnored var onRunRemoteShell: (@MainActor @Sendable (_ nodeID: UUID, _ shellCommand: String) async throws -> (stdout: String, stderr: String, exitCode: Int32))?
    /// Read-only remote SSH probe executor for `RemoteAgentDiscovery`.
    @ObservationIgnored var onRunRemoteProbe: (@MainActor @Sendable (_ nodeID: UUID, _ probeCommand: String) async throws -> String)?
    /// Fetches optional `airtty-hook-bridge` environment variables from the loopback Approval Broker.
    @ObservationIgnored var onFetchBrokerEnv: ((_ sessionID: UUID, _ workspaceRoot: String?) async -> [String: String])?
    /// Captures recent sanitized viewport/OSC-133 excerpt from an active local or remote terminal.
    @ObservationIgnored var onCaptureTerminalExcerpt: (@MainActor (_ sessionID: UUID) async -> TerminalExcerptCapture?)?
    /// Optional test/injection seam returning a custom `AsyncStream<BotCLIStreamEvent>` for a turn.
    @ObservationIgnored var onCustomTurnStream: ((_ bot: WorkbenchBot, _ concreteEngine: String, _ prompt: String, _ runID: UUID) -> AsyncStream<BotCLIStreamEvent>?)?
    /// Returns true if the user is actively viewing `botID`'s main `对话` thread.
    @ObservationIgnored var onIsViewingConversation: ((UUID) -> Bool)?
    /// Returns currently healthy alternate engines for quota failover routing.
    @ObservationIgnored var onHealthyEngines: ((String?) -> [String])?
    /// Callback invoked when a Bot session is promoted/detached to the standalone `终端` section.
    @ObservationIgnored var onDidPromoteSession: ((UUID) -> Void)?

    init(
        persistence: WorkbenchBotPersistence? = nil,
        defaults: UserDefaults? = nil,
        ipcClient: (any AutonomyIPCClientProtocol)? = nil,
        cliRunner: BotCLIRunner = BotCLIRunner(),
        isDemo: Bool = false,
        initialBots: [WorkbenchBot]? = nil
    ) {
        self.persistence = isDemo ? nil : persistence
        self.defaults = isDemo ? nil : defaults
        self.ipcClient = isDemo ? nil : ipcClient
        self.cliRunner = cliRunner
        self.isDemo = isDemo
        self.globalDefaults = Self.loadLocalDefaults(from: self.defaults)
        if let initialBots {
            self.bots = initialBots
        } else if let persistence = self.persistence {
            do {
                var loaded = try persistence.load()
                for idx in loaded.indices {
                    loaded[idx].clearTransientStreamingState()
                }
                self.bots = loaded
            } catch {
                self.bots = []
                self.lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Queries

    var activeBots: [WorkbenchBot] {
        WorkbenchBot.sortForSidebar(bots.filter { !$0.status.isArchived })
    }

    var archivedBots: [WorkbenchBot] {
        bots.filter { $0.status.isArchived }.sorted { $0.updatedAtUnixMs > $1.updatedAtUnixMs }
    }

    /// All terminal `Session` UUIDs currently scoped inside non-archived Bots
    /// (hidden from the standalone `终端` sidebar section unless explicitly detached/promoted).
    var ownedSessionIDs: Set<UUID> {
        var ids = Set<UUID>()
        for bot in bots where !bot.status.isArchived {
            for sid in bot.sessionIDs { ids.insert(sid) }
            for link in bot.terminalLinks { ids.insert(link.sessionID) }
        }
        return ids
    }

    func bot(id: UUID?) -> WorkbenchBot? {
        guard let id else { return nil }
        return bots.first { $0.id == id }
    }

    func bot(owningSession sessionID: UUID) -> WorkbenchBot? {
        bots.first {
            !$0.status.isArchived
                && ($0.sessionIDs.contains(sessionID) || $0.terminalLinks.contains(where: { $0.sessionID == sessionID }))
        }
    }

    func isRunningTurn(_ botID: UUID) -> Bool {
        activeRunBotIDs.contains(botID)
    }

    func unreadConversationCount(for botID: UUID) -> Int {
        unreadConversationCounts[botID] ?? 0
    }

    func clearUnreadConversation(for botID: UUID) {
        if unreadConversationCounts[botID] != nil {
            unreadConversationCounts.removeValue(forKey: botID)
        }
    }

    func effectivePolicy(for bot: WorkbenchBot) -> EffectiveSessionPolicy {
        bot.effectivePolicy(defaults: globalDefaults)
    }

    func detectedCLIs(for nodeID: UUID) -> [DetectedAgentCLI] {
        discoveryByNode[nodeID] ?? []
    }

    func refreshGlobalDefaultsFromStorage() {
        globalDefaults = Self.loadLocalDefaults(from: defaults)
    }

    func syncDefaultsFromDaemon() async {
        refreshGlobalDefaultsFromStorage()
        guard !isDemo, let ipcClient else { return }
        if let remote = try? await ipcClient.fetchAutonomyDefaults(timeout: 2.5) {
            globalDefaults = remote.normalized()
        }
    }

    // MARK: - Lifecycle

    @discardableResult
    func createBot(
        name: String = "",
        goal: String = "",
        primaryNodeID: UUID? = nil,
        workingDirectory: String = "~",
        connectedNodeIDs: [UUID] = [],
        targetNodeIDs: [UUID] = [],
        engine: String = "auto",
        approvalMode: ApprovalMode? = nil,
        quotaStrategy: QuotaExhaustedStrategy? = nil,
        initialSessionID: UUID? = nil,
        initialTerminalLink: WorkbenchBotTerminalLink? = nil,
        spriteID: PixelSpriteID? = nil,
        now: Date = Date()
    ) -> WorkbenchBot {
        let nowMs = WorkbenchBot.nowUnixMs(now)
        let resolvedPrimary = primaryNodeID ?? targetNodeIDs.first ?? WorkbenchNodeItem.localMacNodeID
        let rawConnected = primaryNodeID != nil
            ? connectedNodeIDs + targetNodeIDs
            : connectedNodeIDs + Array(targetNodeIDs.dropFirst())
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = trimmedDir.isEmpty ? "~" : trimmedDir
        let chosenSprite = (spriteID ?? PixelSpriteRegistry.nextSessionSpriteID(
            avoiding: activeBots.map(\.spriteID)
        )).canonicalBuiltInID()
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty
            ? (trimmedGoal.isEmpty ? "Bot \(activeBots.count + 1)" : WorkbenchBot.deriveName(fromGoal: trimmedGoal))
            : trimmedName
        let botID = UUID()
        let sessions = initialSessionID.map { [$0] } ?? (initialTerminalLink.map { [$0.sessionID] } ?? [])
        let links = initialTerminalLink.map { [$0] } ?? []
        let policy = SessionAutonomyPolicy(
            sessionId: botID.uuidString.lowercased(),
            approvalMode: approvalMode,
            quotaStrategy: quotaStrategy,
            preferredEngine: engine == "auto" ? nil : WorkbenchBot.normalizedEngine(engine),
            targetFailoverEngine: nil,
            updatedAtUnixMs: nowMs
        )
        let bot = WorkbenchBot(
            id: botID,
            name: resolvedName,
            goal: trimmedGoal,
            currentStep: trimmedGoal.isEmpty ? "等待指令" : trimmedGoal,
            spriteID: chosenSprite,
            status: .idle,
            primaryNodeID: resolvedPrimary,
            workingDirectory: resolvedDir,
            connectedNodeIDs: rawConnected,
            sessionIDs: sessions,
            activeSessionID: initialSessionID ?? initialTerminalLink?.sessionID,
            activeEngine: engine,
            terminalLinks: links,
            policy: policy,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        )
        bots.insert(bot, at: 0)
        persistBestEffort(now: now)
        if approvalMode != nil || quotaStrategy != nil {
            syncPolicyOverrideIfNeeded(policy)
        }
        return bot
    }

    /// Unified `⌘K` summon entry point from a pure standalone terminal.
    @discardableResult
    func summonBot(
        goal: String,
        nodeID: UUID,
        directory: String?,
        existingSessionID: UUID? = nil,
        engine: String = "auto",
        now: Date = Date()
    ) -> WorkbenchBot {
        let dir = directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDir = (dir?.isEmpty == false) ? dir! : "~"
        let link = existingSessionID.map { sid in
            WorkbenchBotTerminalLink(
                sessionID: sid,
                nodeID: nodeID,
                engine: engine,
                label: nodeID == WorkbenchNodeItem.localMacNodeID ? "主·This Mac" : "主终端",
                isPrimary: true,
                workingDirectory: resolvedDir,
                isInteractiveCLI: false,
                status: .completed,
                updatedAtUnixMs: WorkbenchBot.nowUnixMs(now)
            )
        }
        let created = createBot(
            goal: goal,
            primaryNodeID: nodeID,
            workingDirectory: resolvedDir,
            engine: engine,
            initialSessionID: existingSessionID,
            initialTerminalLink: link,
            now: now
        )
        return dispatchInstruction(
            goal,
            for: created.id,
            preferredNodeID: nodeID,
            directory: resolvedDir,
            now: now
        ) ?? created
    }

    /// Adds another execution node (and optionally its newly created session) to an existing multi-node Bot.
    func attachNode(
        _ nodeID: UUID,
        sessionID: UUID? = nil,
        nodeName: String? = nil,
        engine: String? = nil,
        directory: String? = nil,
        to botID: UUID,
        now: Date = Date()
    ) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        if nodeID != bots[idx].primaryNodeID && !bots[idx].connectedNodeIDs.contains(nodeID) {
            bots[idx].connectedNodeIDs.append(nodeID)
        }
        let dir = directory ?? (nodeID == bots[idx].primaryNodeID ? bots[idx].workingDirectory : "~")
        let resolvedSession = sessionID ?? onEnsureSession?(nodeID, dir)
        if let sid = resolvedSession {
            let label = nodeName ?? (nodeID == WorkbenchNodeItem.localMacNodeID ? "This Mac" : "远端终端")
            let link = WorkbenchBotTerminalLink(
                sessionID: sid,
                nodeID: nodeID,
                engine: engine ?? "auto",
                label: nodeID == bots[idx].primaryNodeID && bots[idx].terminalLinks.isEmpty ? "主·\(label)" : label,
                isPrimary: bots[idx].terminalLinks.isEmpty && nodeID == bots[idx].primaryNodeID,
                workingDirectory: dir,
                isInteractiveCLI: engine != nil,
                status: .running,
                updatedAtUnixMs: nowMs
            )
            bots[idx].upsertTerminalLink(link)
            bots[idx].activeSessionID = sid
        }
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
    }

    func selectBotSession(_ sessionID: UUID, in botID: UUID) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }),
              bots[idx].sessionIDs.contains(sessionID) else { return }
        bots[idx].activeSessionID = sessionID
    }

    /// Detaches/promotes a Bot-owned session so it appears in the standalone `终端` sidebar section.
    @discardableResult
    func detachSessionToStandalone(_ sessionID: UUID, from botID: UUID, now: Date = Date()) -> Bool {
        guard let idx = bots.firstIndex(where: { $0.id == botID }),
              bots[idx].sessionIDs.contains(sessionID) else { return false }
        bots[idx].sessionIDs.removeAll { $0 == sessionID }
        bots[idx].removeTerminalLink(sessionID: sessionID)
        lastSyncedSignatures.removeValue(forKey: sessionID)
        if bots[idx].activeSessionID == sessionID {
            bots[idx].activeSessionID = bots[idx].sessionIDs.first
        }
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
        onDidPromoteSession?(sessionID)
        return true
    }

    func removeClosedSession(_ sessionID: UUID, now: Date = Date()) {
        var mutated = false
        let nowMs = WorkbenchBot.nowUnixMs(now)
        lastSyncedSignatures.removeValue(forKey: sessionID)
        for idx in bots.indices where bots[idx].sessionIDs.contains(sessionID)
            || bots[idx].terminalLinks.contains(where: { $0.sessionID == sessionID }) {
            bots[idx].sessionIDs.removeAll { $0 == sessionID }
            bots[idx].removeTerminalLink(sessionID: sessionID)
            if bots[idx].activeSessionID == sessionID {
                bots[idx].activeSessionID = bots[idx].sessionIDs.first
            }
            bots[idx].updatedAtUnixMs = nowMs
            mutated = true
        }
        if mutated { persistBestEffort(now: now) }
    }

    // MARK: - Sprite, Directory, Naming & Archive

    func updateSprite(_ spriteID: PixelSpriteID, for botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let canonical = spriteID.canonicalBuiltInID()
        guard bots[idx].spriteID != canonical else { return }
        bots[idx].spriteID = canonical
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func updateWorkingDirectory(_ directory: String, for botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "~" : trimmed
        guard bots[idx].workingDirectory != resolved else { return }
        bots[idx].workingDirectory = resolved
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func renameBot(_ botID: UUID, name: String, now: Date = Date()) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].name = trimmed
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func markRead(_ botID: UUID, now: Date = Date()) {
        clearUnreadConversation(for: botID)
        guard let idx = bots.firstIndex(where: { $0.id == botID }),
              bots[idx].hasUnreadCompletion else { return }
        bots[idx].hasUnreadCompletion = false
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func togglePinned(_ botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].isPinned.toggle()
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func archiveBot(_ botID: UUID, now: Date = Date()) {
        cancelActiveTurn(for: botID)
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].status = .archived
        bots[idx].hasUnreadCompletion = false
        clearUnreadConversation(for: botID)
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func unarchiveBot(_ botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].status = bots[idx].lastCompletion != nil ? .completed : .idle
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
        persistBestEffort(now: now)
    }

    func deleteBot(_ botID: UUID, now: Date = Date()) {
        cancelActiveTurn(for: botID)
        clearUnreadConversation(for: botID)
        let before = bots.count
        bots.removeAll { $0.id == botID }
        guard bots.count != before else { return }
        persistBestEffort(now: now)
    }

    func completeBot(_ botID: UUID, summary: TaskCompletionSummary, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        bots[idx].status = .completed
        bots[idx].lastCompletion = summary
        bots[idx].hasUnreadCompletion = true
        bots[idx].resumeTask = nil
        bots[idx].currentStep = summary.summary
        for sIdx in bots[idx].steps.indices where bots[idx].steps[sIdx].status == .running {
            bots[idx].steps[sIdx].status = .completed
            bots[idx].steps[sIdx].updatedAtUnixMs = nowMs
        }
        bots[idx].updatedAtUnixMs = nowMs
        persistBestEffort(now: now)
    }

    func shutdownAllTurns() {
        for botID in Array(activeRunTasks.keys) {
            activeRunTasks.removeValue(forKey: botID)?.cancel()
        }
        activeRunIDs.removeAll()
        activeRunBotIDs.removeAll()
        Task { [cliRunner] in
            await cliRunner.cancelAll()
        }
    }

    func persistBestEffort(now: Date = Date()) {
        guard !isDemo, let persistence else { return }
        do { try persistence.save(bots, now: now); lastError = nil } catch { lastError = error.localizedDescription }
    }

    static func loadLocalDefaults(from defaults: UserDefaults?) -> GlobalAutonomyDefaults {
        guard let data = defaults?.data(forKey: WorkbenchBot.sharedAutonomyDefaultsKey),
              let decoded = try? JSONDecoder().decode(GlobalAutonomyDefaults.self, from: data) else {
            return .lockedDefault
        }
        return decoded.normalized()
    }
}
