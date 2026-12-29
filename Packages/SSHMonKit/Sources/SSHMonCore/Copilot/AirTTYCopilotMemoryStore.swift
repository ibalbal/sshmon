import Foundation
import os

/// Local L1 personal habit & ephemeral session-trajectory store (`PROPOSAL.md §8 · Day-1 [memory]`).
/// - Only closed `CanonicalHabitKind` enum tags and sequence IDs touch disk (`habits-v2.json`); zero raw user args/outputs.
/// - Display blocks (`AirTTYCopilotRecentBlock`) are strictly separated from lossless executable `replayableCommand`
///   candidates (never `.prefix`-truncated, must pass `posixSplitTokens != nil`, so VT100-trimmed `cat note\` never corrupts `cat note\ `).
/// - `blockEventSequenceByKey` preserves `(hostScope, sessionID, blockID) -> sequence` identity across the full
///   `HabitEntry` lifecycle even after `recentRecords` (cap 32) rotates.
/// - `clearAll()` independently commits `migratedLegacyV1 = true` tombstone whenever `memory-v1.json` removal fails.
public final class AirTTYCopilotMemoryStore: Sendable {
    static let maxHabits = 128
    static let maxRecentPerHost = 32
    static let maxPendingLossless = 64
    static let maxRecentDisplayChars = 180
    static let maxReplayableCommandChars = 512

    private let v2FileURL: URL?
    private let legacyV1FileURL: URL?
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(persistenceDirectory: URL?) {
        if let dir = persistenceDirectory?.appendingPathComponent("copilot", isDirectory: true) {
            let v2URL = dir.appendingPathComponent("habits-v2.json")
            let v1URL = dir.appendingPathComponent("memory-v1.json")
            self.v2FileURL = v2URL
            self.legacyV1FileURL = v1URL

            var loadedState = State()
            let fm = FileManager.default

            if fm.fileExists(atPath: v2URL.path) {
                do {
                    let data = try Data(contentsOf: v2URL)
                    let decoded = try JSONDecoder().decode(PersistedV2Payload.self, from: data)
                    loadedState.habits = decoded.habits
                    loadedState.migratedLegacyV1 = decoded.migratedLegacyV1
                    let maxSeq = decoded.habits.flatMap(\.eventSequences).max() ?? decoded.habits.map(\.sequence).max() ?? 0
                    loadedState.nextSequence = max(decoded.nextSequence, maxSeq + 1)
                } catch {
                    loadedState.v2LoadFailedWriteProtected = true
                    loadedState.v2PersistenceError = "读取副驾习惯文件失败（已启用写保护避免覆盖原文件）：\(error.localizedDescription)"
                }
            }

            if fm.fileExists(atPath: v1URL.path) {
                if loadedState.v2LoadFailedWriteProtected {
                    loadedState.legacyCleanupError = "主习惯文件处于写保护状态，暂缓迁移旧版记忆文件。"
                } else {
                    let snapshotBeforeMerge = loadedState
                    var canRemoveLegacy = loadedState.migratedLegacyV1
                    if !loadedState.migratedLegacyV1 {
                        do {
                            let rawData = try Data(contentsOf: v1URL)
                            let legacy = try JSONDecoder().decode(LegacyV1Payload.self, from: rawData)
                            for item in legacy.entries {
                                guard let kind = CanonicalHabitKind.infer(from: item.command) else { continue }
                                let c = max(1, item.count ?? 1)
                                let seq = loadedState.nextSequence
                                loadedState.nextSequence += 1
                                Self.recordHabitOccurrence(
                                    in: &loadedState, hostScope: item.hostScope, kind: kind,
                                    sequence: seq, additionalCount: c, updatedAt: item.updatedAt ?? Date()
                                )
                            }
                            loadedState.migratedLegacyV1 = true
                            do {
                                try Self.writeV2PayloadThrowing(to: v2URL, legacyV1URL: v1URL, state: loadedState, forceKeepTombstone: true)
                                canRemoveLegacy = true
                            } catch {
                                loadedState = snapshotBeforeMerge
                                loadedState.legacyCleanupError = "写入迁移后习惯文件失败：\(error.localizedDescription)"
                            }
                        } catch {
                            loadedState.legacyCleanupError = "迁移旧版记忆文件失败：\(error.localizedDescription)"
                        }
                    }
                    if canRemoveLegacy {
                        do {
                            try fm.removeItem(at: v1URL)
                            loadedState.legacyCleanupError = nil
                            if loadedState.habits.isEmpty {
                                do {
                                    try Self.writeV2PayloadThrowing(to: v2URL, legacyV1URL: v1URL, state: loadedState)
                                } catch {
                                    loadedState.v2PersistenceError = "清理空迁移标记失败：\(error.localizedDescription)"
                                }
                            }
                        } catch {
                            loadedState.legacyCleanupError = "清理旧版记忆文件失败：\(error.localizedDescription)"
                        }
                    }
                }
            }
            let initialState = loadedState
            lock.withLock { $0 = initialState }
        } else {
            self.v2FileURL = nil
            self.legacyV1FileURL = nil
        }
    }

    public var totalEntryCount: Int {
        lock.withLock { Self.distinctEventSequences(in: $0, hostScope: nil).count }
    }

    public var persistedHabitCount: Int {
        lock.withLock { $0.habits.count }
    }

    public var hasPersistedFilesOnDisk: Bool {
        let fm = FileManager.default
        if let v2FileURL, fm.fileExists(atPath: v2FileURL.path) { return true }
        if let legacyV1FileURL, fm.fileExists(atPath: legacyV1FileURL.path) { return true }
        return false
    }

    public var hasClearableContent: Bool {
        totalEntryCount > 0 || hasPersistedFilesOnDisk || lastPersistenceError != nil
    }

    public var lastPersistenceError: String? {
        lock.withLock { $0.combinedError }
    }

    public func memoryNotes(forHostScope hostScope: String, cwd: String) -> [String] {
        _ = cwd
        return lock.withLock { state in
            let scoped = state.habits
                .filter { $0.hostScope == hostScope || $0.hostScope == "global" }
                .sorted { ($0.count, $0.sequence) > ($1.count, $1.sequence) }
            var notes: [String] = []
            var seen = Set<String>()
            for entry in scoped where seen.insert(entry.kind.promptNote).inserted {
                notes.append(entry.kind.promptNote)
                if notes.count == 8 { break }
            }
            return notes
        }
    }

    /// Returns ONLY lossless, un-truncated, `posixSplitTokens`-verified commands in reverse chronological order.
    public func commandHistory(forHostScope hostScope: String, limit: Int = 32) -> [String] {
        lock.withLock { state in
            var seen = Set<String>()
            var result: [String] = []
            for rec in state.recentRecords.reversed() where rec.hostScope == hostScope {
                guard let replayable = rec.replayableCommand else { continue }
                if seen.insert(replayable).inserted {
                    result.append(replayable)
                    if result.count == limit { break }
                }
            }
            return result
        }
    }

    public func recentBlocks(forHostScope hostScope: String, limit: Int = AirTTYCopilotPacket.maxRecentItems) -> [AirTTYCopilotRecentBlock] {
        lock.withLock { state in
            let matching = state.recentRecords
                .filter { $0.hostScope == hostScope }
                .map(\.block)
            return Array(matching.suffix(limit))
        }
    }

    public func isPrefixDismissed(hostScope: String, prefix: String) -> Bool {
        let normalized = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        return lock.withLock { $0.dismissedPrefixesByHost[hostScope]?.contains(normalized) == true }
    }

    public func recordDismissedPrefix(hostScope: String, prefix: String) {
        let normalized = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.withLock { state in
            var set = state.dismissedPrefixesByHost[hostScope] ?? []
            if set.count >= 64 { set.removeAll() }
            set.insert(normalized)
            state.dismissedPrefixesByHost[hostScope] = set
        }
    }

    public func clearDismissedPrefix(hostScope: String, prefix: String) {
        let normalized = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.withLock { state in
            _ = state.dismissedPrefixesByHost[hostScope]?.remove(normalized)
        }
    }

    /// Single unified strict UTF-8 identity validator for lossless executable commands:
    /// requires `canonicalSingleLineCommand(rawCommand) == rawCommand` (never mutates/trims `"cat b \n"` or `"cat b\t"` into `"cat b"`),
    /// zero ANSI escapes, `<= maxReplayableCommandChars`, no secrets/redaction, and closed POSIX tokenization.
    private static func admitStrictLosslessCommand(_ rawCommand: String) -> String? {
        guard AirTTYCopilotSanitizer.stripANSI(rawCommand) == rawCommand,
              let canonical = AirTTYCopilotGuards.canonicalSingleLineCommand(rawCommand),
              canonical == rawCommand,
              canonical.count <= maxReplayableCommandChars,
              !canonical.contains(AirTTYCopilotSanitizer.redactedPlaceholder),
              AirTTYCopilotSanitizer.redactSecrets(canonical) == canonical,
              AirTTYCopilotPacket.posixSplitTokens(canonical) != nil else {
            return nil
        }
        return canonical
    }

    /// Stages a full lossless command delivered into a proven-empty live OSC 133 `133;B` block (`blockID`).
    /// Requires non-optional `expectedEditGeneration` and records ONLY unconfirmed pending provenance —
    /// NEVER entering `commandHistory` or `habits` until `recordCompletedBlock` confirms explicit `exitCode == 0`
    /// with matching `133;C`-frozen `observedEditGeneration`.
    public func stagePendingLosslessCommand(
        hostScope: String,
        sessionID: UUID,
        blockID: UInt64,
        expectedEditGeneration: UInt64,
        command: String
    ) {
        guard blockID != 0, let strict = Self.admitStrictLosslessCommand(command) else { return }
        let key = BlockEventKey(hostScope: hostScope, sessionID: sessionID, blockID: blockID)
        lock.withLock { state in
            state.dismissedPrefixesByHost[hostScope]?.remove(strict)
            state.pendingLosslessByKey[key] = PendingLosslessDelivery(
                command: strict, expectedEditGeneration: expectedEditGeneration
            )
            state.pendingLosslessOrder.removeAll { $0 == key }
            state.pendingLosslessOrder.append(key)
            if state.pendingLosslessOrder.count > Self.maxPendingLossless {
                let evicted = state.pendingLosslessOrder.removeFirst()
                state.pendingLosslessByKey.removeValue(forKey: evicted)
            }
        }
    }

    public func discardPendingLosslessCommand(hostScope: String, sessionID: UUID, blockID: UInt64) {
        let key = BlockEventKey(hostScope: hostScope, sessionID: sessionID, blockID: blockID)
        lock.withLock { state in
            if state.pendingLosslessByKey.removeValue(forKey: key) != nil {
                state.pendingLosslessOrder.removeAll { $0 == key }
            }
        }
    }

    public func discardPendingLosslessCommands(hostScope: String? = nil, sessionID: UUID) {
        lock.withLock { state in
            state.pendingLosslessOrder.removeAll {
                $0.sessionID == sessionID && (hostScope == nil || $0.hostScope == hostScope)
            }
            state.pendingLosslessByKey = state.pendingLosslessByKey.filter { key, _ in
                !(key.sessionID == sessionID && (hostScope == nil || key.hostScope == hostScope))
            }
        }
    }

    public func recordCompletedBlock(
        hostScope: String,
        sessionID: UUID? = nil,
        cwd: String = "/",
        block: AirTTYCopilotRecentBlock,
        provenance: AirTTYCopilotCommandProvenance = .terminalScreenSnapshot,
        observedEditGeneration: UInt64? = nil
    ) {
        _ = cwd
        let strippedANSI = AirTTYCopilotSanitizer.stripANSI(block.command)
        let trimmedScreen = strippedANSI.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalOpt = AirTTYCopilotGuards.canonicalSingleLineCommand(strippedANSI)
        let baseCommand = canonicalOpt ?? trimmedScreen
        let cleanCmd = AirTTYCopilotSanitizer.redactSecrets(baseCommand)
        guard !cleanCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let isSecretFree = (canonicalOpt != nil)
            && (cleanCmd == canonicalOpt)
            && !cleanCmd.contains(AirTTYCopilotSanitizer.redactedPlaceholder)
        let directLossless: String? = (provenance == .losslessVerified && !block.isTruncated && block.exitCode == 0)
            ? Self.admitStrictLosslessCommand(block.command)
            : nil

        let isDisplayTruncated = block.isTruncated || cleanCmd.count > Self.maxRecentDisplayChars
        let displayCmd = cleanCmd.count > Self.maxRecentDisplayChars
            ? String(cleanCmd.prefix(Self.maxRecentDisplayChars))
            : cleanCmd
        let cleanOut = AirTTYCopilotSanitizer.sanitizeLines(
            block.output, maxLines: AirTTYCopilotPacket.maxRecentLines, maxChars: AirTTYCopilotPacket.maxRecentChars
        ).joined(separator: "\n")
        let sanitizedBlock = AirTTYCopilotRecentBlock(
            blockID: block.blockID, command: displayCmd, exitCode: block.exitCode,
            output: cleanOut, isTruncated: isDisplayTruncated
        )

        lock.withLock { state in
            var consumedPending: PendingLosslessDelivery?
            if let sid = sessionID, sanitizedBlock.blockID != 0 {
                let pendingKey = BlockEventKey(hostScope: hostScope, sessionID: sid, blockID: sanitizedBlock.blockID)
                consumedPending = state.pendingLosslessByKey.removeValue(forKey: pendingKey)
                if consumedPending != nil {
                    state.pendingLosslessOrder.removeAll { $0 == pendingKey }
                }
            }

            let replayable: String?
            if let directLossless {
                replayable = directLossless
            } else if provenance == .terminalScreenSnapshot,
                      !block.isTruncated,
                      block.exitCode == 0,
                      let pending = consumedPending,
                      let observedGen = observedEditGeneration,
                      pending.expectedEditGeneration == observedGen,
                      trimmedScreen == pending.command.trimmingCharacters(in: .whitespacesAndNewlines) {
                replayable = pending.command
            } else {
                replayable = nil
            }

            let habitCandidate = replayable ?? (isSecretFree ? cleanCmd : nil)
            let inferredKind = (block.exitCode == 0) ? habitCandidate.flatMap(CanonicalHabitKind.infer(from:)) : nil
            if block.exitCode == 0, let cleared = habitCandidate {
                state.dismissedPrefixesByHost[hostScope]?.remove(cleared)
            }
            var habitsMutatedByReplace = false
            if let sid = sessionID, sanitizedBlock.blockID != 0 {
                let eventKey = BlockEventKey(hostScope: hostScope, sessionID: sid, blockID: sanitizedBlock.blockID)
                var replacedSeqs = Set<UInt64>()
                if let ledgerSeq = state.blockEventSequenceByKey[eventKey] {
                    replacedSeqs.insert(ledgerSeq)
                }
                for rec in state.recentRecords where rec.hostScope == hostScope && rec.sessionID == sid && rec.block.blockID == sanitizedBlock.blockID {
                    replacedSeqs.insert(rec.sequence)
                }
                if !replacedSeqs.isEmpty {
                    habitsMutatedByReplace = Self.removeEventSequencesFromState(
                        replacedSeqs, hostScope: hostScope, in: &state
                    )
                }
                let seq = state.nextSequence
                state.nextSequence += 1
                state.blockEventSequenceByKey[eventKey] = seq
                Self.appendRecentRecord(
                    in: &state,
                    record: EphemeralRecentRecord(
                        hostScope: hostScope, sessionID: sessionID, block: sanitizedBlock,
                        replayableCommand: replayable, sequence: seq
                    )
                )
                if let kind = inferredKind {
                    Self.recordHabitOccurrence(in: &state, hostScope: hostScope, kind: kind, sequence: seq)
                    if let v2FileURL { Self.writeV2Payload(to: v2FileURL, legacyV1URL: legacyV1FileURL, state: &state) }
                } else if habitsMutatedByReplace, let v2FileURL {
                    Self.writeV2Payload(to: v2FileURL, legacyV1URL: legacyV1FileURL, state: &state)
                }
                Self.pruneBlockEventLedger(in: &state)
                return
            }

            let seq = state.nextSequence
            state.nextSequence += 1
            Self.appendRecentRecord(
                in: &state,
                record: EphemeralRecentRecord(
                    hostScope: hostScope, sessionID: sessionID, block: sanitizedBlock,
                    replayableCommand: replayable, sequence: seq
                )
            )
            if let kind = inferredKind {
                Self.recordHabitOccurrence(in: &state, hostScope: hostScope, kind: kind, sequence: seq)
                if let v2FileURL { Self.writeV2Payload(to: v2FileURL, legacyV1URL: legacyV1FileURL, state: &state) }
            }
        }
    }

    public func clearEphemeralSessionContext() {
        lock.withLock { state in
            state.clearEphemeralMemory()
            Self.pruneBlockEventLedger(in: &state)
        }
    }

    @discardableResult
    public func forgetLast(count: Int, hostScope: String? = nil) throws -> Int {
        guard count > 0 else { return 0 }
        return try lock.withLock { state in
            let targetSeqs = Set(Self.distinctEventSequences(in: state, hostScope: hostScope).prefix(count))
            guard !targetSeqs.isEmpty else { return 0 }

            let previousHabits = state.habits
            let previousRecents = state.recentRecords
            let previousLedger = state.blockEventSequenceByKey
            let habitsMutated = Self.removeEventSequencesFromState(targetSeqs, hostScope: hostScope, in: &state)
            Self.pruneBlockEventLedger(in: &state)

            if habitsMutated, let v2FileURL {
                do {
                    try Self.writeV2PayloadThrowing(to: v2FileURL, legacyV1URL: legacyV1FileURL, state: state)
                    state.v2PersistenceError = nil
                    Self.retryLegacyCleanupIfMigrated(legacyV1URL: legacyV1FileURL, state: &state)
                } catch {
                    state.habits = previousHabits
                    state.recentRecords = previousRecents
                    state.blockEventSequenceByKey = previousLedger
                    state.v2PersistenceError = error.localizedDescription
                    throw error
                }
            }
            return targetSeqs.count
        }
    }

    public func clearAll() throws {
        try lock.withLock { state in
            let fm = FileManager.default
            // Delete legacy `memory-v1.json` FIRST! If removal fails, UNCONDITIONALLY establish
            // `migratedLegacyV1 = true` (even if initial migration had failed earlier) and write the
            // empty tombstone so restart NEVER imports forgotten legacy habits!
            if let legacyV1FileURL, fm.fileExists(atPath: legacyV1FileURL.path) {
                do {
                    try fm.removeItem(at: legacyV1FileURL)
                    state.legacyCleanupError = nil
                } catch {
                    state.clearAllMemory()
                    state.v2LoadFailedWriteProtected = false
                    state.v2PersistenceError = nil
                    state.migratedLegacyV1 = true
                    state.legacyCleanupError = "清理旧版记忆文件失败：\(error.localizedDescription)"
                    if let v2FileURL {
                        do {
                            try Self.writeV2PayloadThrowing(
                                to: v2FileURL, legacyV1URL: legacyV1FileURL, state: state, forceKeepTombstone: true
                            )
                        } catch let writeErr {
                            state.v2PersistenceError = "保留迁移标记失败：\(writeErr.localizedDescription)"
                        }
                    }
                    throw error
                }
            }
            if let v2FileURL, fm.fileExists(atPath: v2FileURL.path) {
                do {
                    try fm.removeItem(at: v2FileURL)
                } catch {
                    state.v2PersistenceError = error.localizedDescription
                    throw error
                }
            }
            state.clearAllMemory()
            state.v2LoadFailedWriteProtected = false
            state.v2PersistenceError = nil
            state.legacyCleanupError = nil
        }
    }
}
