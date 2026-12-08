import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Pure `@Observable` store coordinating first-class `WorkbenchBot`s across 1..N execution nodes,
/// scoped underlying PTY sessions, per-Bot autonomy/quota policies, and atomic `0600` persistence.
@MainActor
@Observable
final class WorkbenchBotStore {
    var bots: [WorkbenchBot] = []
    var globalDefaults: GlobalAutonomyDefaults = .lockedDefault
    var lastError: String?

    @ObservationIgnored let persistence: WorkbenchBotPersistence?
    @ObservationIgnored let defaults: UserDefaults?
    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored var ipcClient: (any AutonomyIPCClientProtocol)?
    /// Callback invoked when a Bot needs a real PTY session opened on `nodeID` (optional `directory`).
    @ObservationIgnored var onEnsureSession: ((UUID, String?) -> UUID?)?
    /// Callback invoked to send a sanitized instruction string into a Bot's target terminal session.
    @ObservationIgnored var onDeliverInstruction: ((UUID, String) -> Bool)?
    /// Callback invoked when a Bot session is promoted/detached to the standalone `终端` section.
    @ObservationIgnored var onDidPromoteSession: ((UUID) -> Void)?

    init(
        persistence: WorkbenchBotPersistence? = nil,
        defaults: UserDefaults? = nil,
        ipcClient: (any AutonomyIPCClientProtocol)? = nil,
        isDemo: Bool = false,
        initialBots: [WorkbenchBot]? = nil
    ) {
        self.persistence = isDemo ? nil : persistence
        self.defaults = isDemo ? nil : defaults
        self.ipcClient = isDemo ? nil : ipcClient
        self.isDemo = isDemo
        self.globalDefaults = Self.loadLocalDefaults(from: self.defaults)
        if let initialBots {
            self.bots = initialBots
        } else if let persistence = self.persistence {
            do {
                self.bots = try persistence.load()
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
        }
        return ids
    }

    func bot(id: UUID?) -> WorkbenchBot? {
        guard let id else { return nil }
        return bots.first { $0.id == id }
    }

    func bot(owningSession sessionID: UUID) -> WorkbenchBot? {
        bots.first { !$0.status.isArchived && $0.sessionIDs.contains(sessionID) }
    }

    func effectivePolicy(for bot: WorkbenchBot) -> EffectiveSessionPolicy {
        bot.effectivePolicy(defaults: globalDefaults)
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

    // MARK: - Lifecycle & Dispatch

    @discardableResult
    func createBot(
        name: String = "",
        goal: String = "",
        targetNodeIDs: [UUID],
        engine: String = "auto",
        initialSessionID: UUID? = nil,
        spriteID: PixelSpriteID? = nil,
        now: Date = Date()
    ) -> WorkbenchBot {
        let nowMs = WorkbenchBot.nowUnixMs(now)
        let resolvedNodes = targetNodeIDs.isEmpty ? [WorkbenchNodeItem.localMacNodeID] : targetNodeIDs
        let chosenSprite = (spriteID ?? PixelSpriteRegistry.nextSessionSpriteID(
            avoiding: activeBots.map(\.spriteID)
        )).canonicalBuiltInID()
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty
            ? (trimmedGoal.isEmpty ? "Bot \(activeBots.count + 1)" : WorkbenchBot.deriveName(fromGoal: trimmedGoal))
            : trimmedName
        let sessions = initialSessionID.map { [$0] } ?? []
        let bot = WorkbenchBot(
            name: resolvedName,
            goal: trimmedGoal,
            currentStep: trimmedGoal.isEmpty ? "等待指令" : trimmedGoal,
            spriteID: chosenSprite,
            status: .idle,
            targetNodeIDs: resolvedNodes,
            sessionIDs: sessions,
            activeSessionID: initialSessionID,
            activeEngine: engine,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        )
        bots.insert(bot, at: 0)
        persistBestEffort(now: now)
        return bot
    }

    /// Dispatches a new or follow-up natural-language instruction to a Bot (supports persistent reuse!).
    @discardableResult
    func dispatchInstruction(
        _ rawInstruction: String,
        for botID: UUID,
        preferredNodeID: UUID? = nil,
        directory: String? = nil,
        now: Date = Date()
    ) -> WorkbenchBot? {
        let text = rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let idx = bots.firstIndex(where: { $0.id == botID }) else { return nil }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        var bot = bots[idx]
        if bot.goal.isEmpty {
            bot.goal = text
            if bot.name.hasPrefix("Bot ") || bot.name == "新 Bot" || bot.name.isEmpty {
                bot.name = WorkbenchBot.deriveName(fromGoal: text)
            }
        }
        bot.currentStep = WorkbenchBot.deriveName(fromGoal: text, maxCharacters: 34)
        bot.status = .working
        bot.hasUnreadCompletion = false
        bot.resumeTask = nil
        bot.updatedAtUnixMs = nowMs

        let targetNode = preferredNodeID ?? bot.targetNodeIDs.first ?? WorkbenchNodeItem.localMacNodeID
        if !bot.targetNodeIDs.contains(targetNode) {
            bot.targetNodeIDs.append(targetNode)
        }
        for sIdx in bot.steps.indices where bot.steps[sIdx].status == .running {
            bot.steps[sIdx].status = .completed
            bot.steps[sIdx].updatedAtUnixMs = nowMs
        }
        bot.steps.append(WorkbenchBotStep(
            title: bot.currentStep,
            nodeID: targetNode,
            status: .running,
            detail: text == bot.currentStep ? nil : text,
            updatedAtUnixMs: nowMs
        ))

        if bot.activeSessionID == nil, let spawned = onEnsureSession?(targetNode, directory) {
            if !bot.sessionIDs.contains(spawned) {
                bot.sessionIDs.append(spawned)
            }
            bot.activeSessionID = spawned
        }
        bots[idx] = bot
        persistBestEffort(now: now)

        if let sid = bot.activeSessionID {
            _ = onDeliverInstruction?(sid, text)
        }
        return bot
    }

    /// Unified `⌘K` summon entry point from a pure standalone terminal (absorbs Autopilot / AIOps triage).
    @discardableResult
    func summonBot(
        goal: String,
        nodeID: UUID,
        directory: String?,
        existingSessionID: UUID? = nil,
        engine: String = "auto",
        now: Date = Date()
    ) -> WorkbenchBot {
        let created = createBot(
            goal: goal,
            targetNodeIDs: [nodeID],
            engine: engine,
            initialSessionID: existingSessionID,
            now: now
        )
        return dispatchInstruction(
            goal,
            for: created.id,
            preferredNodeID: nodeID,
            directory: directory,
            now: now
        ) ?? created
    }

    /// Adds another execution node (and optionally its newly created session) to an existing multi-node Bot.
    func attachNode(_ nodeID: UUID, sessionID: UUID? = nil, to botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        if !bots[idx].targetNodeIDs.contains(nodeID) {
            bots[idx].targetNodeIDs.append(nodeID)
        }
        let resolvedSession = sessionID ?? onEnsureSession?(nodeID, nil)
        if let sid = resolvedSession {
            if !bots[idx].sessionIDs.contains(sid) {
                bots[idx].sessionIDs.append(sid)
            }
            bots[idx].activeSessionID = sid
        }
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now)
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
        for idx in bots.indices where bots[idx].sessionIDs.contains(sessionID) {
            bots[idx].sessionIDs.removeAll { $0 == sessionID }
            if bots[idx].activeSessionID == sessionID {
                bots[idx].activeSessionID = bots[idx].sessionIDs.first
            }
            bots[idx].updatedAtUnixMs = nowMs
            mutated = true
        }
        if mutated { persistBestEffort(now: now) }
    }

    // MARK: - Sprite, Policy, Naming & Archive

    func updateSprite(_ spriteID: PixelSpriteID, for botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        let canonical = spriteID.canonicalBuiltInID()
        guard bots[idx].spriteID != canonical else { return }
        bots[idx].spriteID = canonical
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
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].status = .archived; bots[idx].hasUnreadCompletion = false
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now); persistBestEffort(now: now)
    }

    func unarchiveBot(_ botID: UUID, now: Date = Date()) {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        bots[idx].status = bots[idx].lastCompletion != nil ? .completed : .idle
        bots[idx].updatedAtUnixMs = WorkbenchBot.nowUnixMs(now); persistBestEffort(now: now)
    }

    func deleteBot(_ botID: UUID, now: Date = Date()) {
        let before = bots.count; bots.removeAll { $0.id == botID }
        guard bots.count != before else { return }; persistBestEffort(now: now)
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
