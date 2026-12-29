import Foundation

/// Closed-enum persistence models and backward-compatible Codable schemas for `AirTTYCopilotMemoryStore`.
extension AirTTYCopilotMemoryStore {
    public enum CanonicalHabitKind: String, Codable, CaseIterable, Sendable {
        case gitPullRebase, gitPullNoRebase, gitSwitch, gitCheckout
        case dockerComposeV2, dockerComposeV1, ripgrep, pnpm, uv

        public var promptNote: String {
            switch self {
            case .gitPullRebase: "prefers git pull --rebase"
            case .gitPullNoRebase: "prefers git pull --no-rebase"
            case .gitSwitch: "prefers git switch over git checkout"
            case .gitCheckout: "prefers git checkout"
            case .dockerComposeV2: "prefers docker compose v2"
            case .dockerComposeV1: "prefers docker-compose"
            case .ripgrep: "prefers rg for text search"
            case .pnpm: "prefers pnpm"
            case .uv: "prefers uv for python"
            }
        }

        public static func infer(from sanitizedCommand: String) -> CanonicalHabitKind? {
            guard let toks = AirTTYCopilotPacket.posixSplitTokens(sanitizedCommand), !toks.isEmpty else { return nil }
            var idx = 0
            while idx < toks.count, toks[idx] == "sudo" { idx += 1 }
            guard idx < toks.count else { return nil }
            let head = URL(fileURLWithPath: toks[idx]).lastPathComponent
            let args = Array(toks[(idx + 1)...])
            switch head {
            case "git":
                guard let sub = args.first else { return nil }
                if sub == "pull" {
                    if args.contains("--rebase") || args.contains("-r") { return .gitPullRebase }
                    if args.contains("--no-rebase") { return .gitPullNoRebase }
                } else if sub == "switch" { return .gitSwitch }
                else if sub == "checkout" { return .gitCheckout }
                return nil
            case "docker": return (args.first == "compose") ? .dockerComposeV2 : nil
            case "docker-compose": return .dockerComposeV1
            case "rg": return .ripgrep
            case "pnpm": return .pnpm
            case "uv": return .uv
            default: return nil
            }
        }
    }

    public struct HabitEntry: Codable, Equatable, Sendable {
        public var id: UUID
        public var hostScope: String
        public var kind: CanonicalHabitKind
        public var count: Int
        public var sequence: UInt64
        public var eventSequences: [UInt64]
        public var updatedAt: Date

        private enum CodingKeys: String, CodingKey {
            case id, hostScope, kind, count, sequence, eventSequences, updatedAt
        }

        public init(
            id: UUID = UUID(), hostScope: String, kind: CanonicalHabitKind,
            count: Int = 1, sequence: UInt64, eventSequences: [UInt64]? = nil, updatedAt: Date = Date()
        ) {
            self.id = id; self.hostScope = hostScope; self.kind = kind
            let resolvedSeqs = (eventSequences?.isEmpty == false) ? eventSequences! : [sequence]
            self.eventSequences = resolvedSeqs
            self.count = max(count, resolvedSeqs.count)
            self.sequence = resolvedSeqs.max() ?? sequence
            self.updatedAt = updatedAt
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let id = try c.decode(UUID.self, forKey: .id)
            let hostScope = try c.decode(String.self, forKey: .hostScope)
            let kind = try c.decode(CanonicalHabitKind.self, forKey: .kind)
            let count = try c.decode(Int.self, forKey: .count)
            let sequence = try c.decode(UInt64.self, forKey: .sequence)
            let eventSequences = try c.decodeIfPresent([UInt64].self, forKey: .eventSequences)
            let updatedAt = try c.decode(Date.self, forKey: .updatedAt)
            self.init(
                id: id, hostScope: hostScope, kind: kind, count: count,
                sequence: sequence, eventSequences: eventSequences, updatedAt: updatedAt
            )
        }
    }

    struct PersistedV2Payload: Codable {
        var version: Int = 2
        var nextSequence: UInt64 = 1
        var migratedLegacyV1: Bool = false
        var habits: [HabitEntry] = []

        private enum CodingKeys: String, CodingKey {
            case version, nextSequence, migratedLegacyV1, habits
        }

        init(version: Int = 2, nextSequence: UInt64 = 1, migratedLegacyV1: Bool = false, habits: [HabitEntry] = []) {
            self.version = version; self.nextSequence = nextSequence
            self.migratedLegacyV1 = migratedLegacyV1; self.habits = habits
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 2
            self.nextSequence = try c.decodeIfPresent(UInt64.self, forKey: .nextSequence) ?? 1
            self.migratedLegacyV1 = try c.decodeIfPresent(Bool.self, forKey: .migratedLegacyV1) ?? false
            self.habits = try c.decodeIfPresent([HabitEntry].self, forKey: .habits) ?? []
        }
    }

    struct LegacyV1Entry: Decodable {
        var hostScope: String
        var command: String
        var count: Int?
        var updatedAt: Date?
    }

    struct LegacyV1Payload: Decodable {
        var entries: [LegacyV1Entry] = []
    }

    struct BlockEventKey: Hashable, Sendable {
        let hostScope: String
        let sessionID: UUID
        let blockID: UInt64
    }

    struct EphemeralRecentRecord: Sendable {
        var hostScope: String
        var sessionID: UUID?
        var block: AirTTYCopilotRecentBlock
        /// Lossless, un-truncated, `posixSplitTokens`-valid command admitted ONLY upon `exitCode == 0` completion.
        var replayableCommand: String?
        var sequence: UInt64
    }

    struct PendingLosslessDelivery: Sendable {
        let command: String
        let expectedEditGeneration: UInt64
    }

    struct State {
        var nextSequence: UInt64 = 1
        var migratedLegacyV1: Bool = false
        var v2LoadFailedWriteProtected: Bool = false
        var habits: [HabitEntry] = []
        var recentRecords: [EphemeralRecentRecord] = []
        var blockEventSequenceByKey: [BlockEventKey: UInt64] = [:]
        var pendingLosslessByKey: [BlockEventKey: PendingLosslessDelivery] = [:]
        var pendingLosslessOrder: [BlockEventKey] = []
        var dismissedPrefixesByHost: [String: Set<String>] = [:]
        var v2PersistenceError: String?
        var legacyCleanupError: String?

        var combinedError: String? {
            let parts = [v2PersistenceError, legacyCleanupError].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: "；")
        }

        /// Single owner for clearing ephemeral session records, pending lossless deliveries, and dismissed prefixes.
        mutating func clearEphemeralMemory() {
            recentRecords.removeAll()
            pendingLosslessByKey.removeAll()
            pendingLosslessOrder.removeAll()
            dismissedPrefixesByHost.removeAll()
        }

        /// Single owner for wiping all persisted and ephemeral memory state across every `clearAll()` path.
        mutating func clearAllMemory() {
            habits.removeAll()
            blockEventSequenceByKey.removeAll()
            clearEphemeralMemory()
        }
    }

    @discardableResult
    static func removeEventSequencesFromState(
        _ targetSeqs: Set<UInt64>, hostScope: String?, in state: inout State
    ) -> Bool {
        var habitsMutated = false
        var updatedHabits: [HabitEntry] = []
        updatedHabits.reserveCapacity(state.habits.count)
        for var entry in state.habits {
            guard hostScope == nil || entry.hostScope == hostScope else { updatedHabits.append(entry); continue }
            let removedHere = entry.eventSequences.filter { targetSeqs.contains($0) }.count
            if removedHere > 0 {
                habitsMutated = true
                entry.eventSequences.removeAll { targetSeqs.contains($0) }
                entry.count = max(0, entry.count - removedHere)
                if !entry.eventSequences.isEmpty && entry.count > 0 {
                    entry.sequence = entry.eventSequences.max() ?? entry.sequence
                    updatedHabits.append(entry)
                }
            } else {
                updatedHabits.append(entry)
            }
        }
        if habitsMutated { state.habits = updatedHabits }
        state.recentRecords.removeAll { rec in
            (hostScope == nil || rec.hostScope == hostScope) && targetSeqs.contains(rec.sequence)
        }
        return habitsMutated
    }

    static func pruneBlockEventLedger(in state: inout State) {
        let liveSeqs = Set(distinctEventSequences(in: state, hostScope: nil))
        state.blockEventSequenceByKey = state.blockEventSequenceByKey.filter { liveSeqs.contains($0.value) }
    }

    static func distinctEventSequences(in state: State, hostScope: String?) -> [UInt64] {
        var seqs = Set<UInt64>()
        for h in state.habits where (hostScope == nil || h.hostScope == hostScope) {
            if h.eventSequences.isEmpty { seqs.insert(h.sequence) } else { seqs.formUnion(h.eventSequences) }
        }
        for r in state.recentRecords where (hostScope == nil || r.hostScope == hostScope) { seqs.insert(r.sequence) }
        return seqs.sorted(by: >)
    }

    static func appendRecentRecord(in state: inout State, record: EphemeralRecentRecord) {
        state.recentRecords.append(record)
        let hostIndices = state.recentRecords.indices.filter { state.recentRecords[$0].hostScope == record.hostScope }
        if hostIndices.count > maxRecentPerHost {
            let dropSet = Set(hostIndices.prefix(hostIndices.count - maxRecentPerHost))
            state.recentRecords = state.recentRecords.enumerated().compactMap { dropSet.contains($0.offset) ? nil : $0.element }
        }
    }

    static func recordHabitOccurrence(
        in state: inout State, hostScope: String, kind: CanonicalHabitKind,
        sequence: UInt64, additionalCount: Int = 1, updatedAt: Date = Date()
    ) {
        if let idx = state.habits.firstIndex(where: { $0.hostScope == hostScope && $0.kind == kind }) {
            state.habits[idx].count += additionalCount
            state.habits[idx].sequence = sequence
            state.habits[idx].eventSequences.append(sequence)
            if state.habits[idx].eventSequences.count > 512 {
                let overflow = state.habits[idx].eventSequences.count - 512
                state.habits[idx].eventSequences.removeFirst(overflow)
            }
            state.habits[idx].updatedAt = updatedAt
        } else {
            state.habits.append(HabitEntry(
                hostScope: hostScope, kind: kind, count: additionalCount,
                sequence: sequence, eventSequences: [sequence], updatedAt: updatedAt
            ))
            if state.habits.count > maxHabits {
                state.habits.sort { $0.sequence < $1.sequence }
                state.habits.removeFirst(state.habits.count - maxHabits)
            }
        }
    }

    static func retryLegacyCleanupIfMigrated(legacyV1URL: URL?, state: inout State) {
        guard state.migratedLegacyV1, let legacyV1URL, FileManager.default.fileExists(atPath: legacyV1URL.path) else {
            if let legacyV1URL, !FileManager.default.fileExists(atPath: legacyV1URL.path) {
                state.legacyCleanupError = nil
            }
            return
        }
        do {
            try FileManager.default.removeItem(at: legacyV1URL)
            state.legacyCleanupError = nil
        } catch {
            state.legacyCleanupError = "清理旧版记忆文件失败：\(error.localizedDescription)"
        }
    }

    static func writeV2Payload(to fileURL: URL, legacyV1URL: URL?, state: inout State) {
        do {
            try writeV2PayloadThrowing(to: fileURL, legacyV1URL: legacyV1URL, state: state)
            state.v2PersistenceError = nil
            retryLegacyCleanupIfMigrated(legacyV1URL: legacyV1URL, state: &state)
        } catch {
            state.v2PersistenceError = error.localizedDescription
        }
    }

    static func writeV2PayloadThrowing(
        to fileURL: URL, legacyV1URL: URL?, state: State, forceKeepTombstone: Bool = false
    ) throws {
        if state.v2LoadFailedWriteProtected {
            throw NSError(domain: "AirTTYCopilotMemoryStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "习惯文件读取失败已进入写保护状态，请先在设置中清空损坏文件。",
            ])
        }
        let fm = FileManager.default
        let legacyStillOnDisk = (legacyV1URL.map { fm.fileExists(atPath: $0.path) } == true)
        let mustPreserveMigrationTombstone = state.migratedLegacyV1 && (forceKeepTombstone || legacyStillOnDisk)
        if state.habits.isEmpty && !mustPreserveMigrationTombstone {
            if fm.fileExists(atPath: fileURL.path) { try fm.removeItem(at: fileURL) }
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload = PersistedV2Payload(
            version: 2, nextSequence: state.nextSequence, migratedLegacyV1: state.migratedLegacyV1, habits: state.habits
        )
        let data = try JSONEncoder().encode(payload)
        try data.write(to: fileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
