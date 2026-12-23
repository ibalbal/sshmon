import Foundation
import Observation
import SSHMonCore
import SSHMonShared

/// Identifiable launch target for the read-only structured transcript sheet (D4).
public struct TranscriptSheetTarget: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { sessionId }
    public let sessionId: String
    public let title: String
    public let nodeName: String
    public let shareId: String?

    public init(sessionId: String, title: String, nodeName: String, shareId: String? = nil) {
        self.sessionId = sessionId
        self.title = title
        self.nodeName = nodeName
        let trimmedShare = shareId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.shareId = (trimmedShare?.isEmpty == false) ? trimmedShare : nil
    }
}

/// Identifiable launch target for `MobileShareCollabSheet`.
public struct ShareCollabSheetTarget: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { shareId }
    public let shareId: String
    public let title: String
    public let isOwner: Bool

    public init(shareId: String, title: String, isOwner: Bool) {
        self.shareId = shareId
        self.title = title
        self.isOwner = isOwner
    }
}

/// Horizontal filter chips in `MobileTranscriptSheetView`.
public enum TranscriptFilterMode: String, CaseIterable, Identifiable, Sendable {
    case all, thought, tool, approval, error
    public var id: String { rawValue }

    public func matches(_ kind: StructuredTranscriptKind) -> Bool {
        switch self {
        case .all: return true
        case .thought: return kind == .thoughtSummary || kind == .assistantText
        case .tool: return kind == .toolCall || kind == .toolResult
        case .approval: return kind == .approval
        case .error: return kind == .error
        }
    }
}

/// Combined server + independent local SHA-256 verification status for team audit chains.
public enum AuditDualVerificationState: Equatable, Sendable {
    case idle
    case verifying
    case verified(count: Int, headSeq: Int64, headHash: String, localFullChain: Bool)
    case broken(seq: Int64, detail: String)
    case unavailable(String)
}

/// Pure `@Observable` store managing M5 read-only transcripts, team RBAC, hash-chained audit logs,
/// multi-region relay selection, non-secret connector status, and collaborative share hard locks (N8).
@Observable
@MainActor
public final class MobileEcosystemStore {
    public static let maxCachedTranscriptEntries = 500
    public static let maxExportTranscriptUTF8Bytes = 256 * 1_024
    public static let maxLocalVerifyPages = 5
    static let relayPrefKeyPrefix = "ios.ecosystem.preferredRelayRegion.v1."

    public internal(set) var teams: [TeamSummary] = []
    public internal(set) var selectedTeamID: String?
    public internal(set) var members: [TeamMemberRecord] = []
    public internal(set) var auditEntries: [TeamAuditEntry] = []
    public internal(set) var auditNextBeforeSeq: Int64 = 0
    public var auditActionFilter: String = ""
    public var auditActorFilter: String = ""
    public internal(set) var auditVerification: AuditDualVerificationState = .idle

    public internal(set) var relays: [RelayRegionInfo] = []
    public internal(set) var preferredRelayRegionCode: String?
    public internal(set) var connectors: [ConnectorStatus] = []

    public internal(set) var sharePoliciesByID: [String: ShareCollabPolicy] = [:]
    public internal(set) var revokedShareIDs: Set<String> = []
    public internal(set) var sessionShareIDMap: [String: String] = [:]

    public var activeTranscriptTarget: TranscriptSheetTarget?
    public var activeCollabSheetTarget: ShareCollabSheetTarget?
    public internal(set) var transcriptsBySessionID: [String: StructuredTranscriptResponse] = [:]
    public var transcriptFilter: TranscriptFilterMode = .all
    public internal(set) var transcriptIsPreM5: Bool = false

    public internal(set) var isLoadingGovernance: Bool = false
    public internal(set) var isLoadingAudit: Bool = false
    public internal(set) var isLoadingMoreAudit: Bool = false
    public internal(set) var isLoadingTranscript: Bool = false
    public internal(set) var isUpdatingShareCollab: Bool = false

    public internal(set) var isServerPreM5: Bool = false
    public internal(set) var requiresTeamLicense: Bool = false
    public internal(set) var licenseHintMessage: String = ""
    public var feedbackMessage: String = ""
    public var lastError: String = ""

    /// Monotonic generation counters preventing stale in-flight async responses from mutating state.
    public internal(set) var sessionGeneration: UInt64 = 0
    public internal(set) var teamGeneration: UInt64 = 0
    public internal(set) var auditGeneration: UInt64 = 0
    public internal(set) var verifyGeneration: UInt64 = 0
    @ObservationIgnored var transcriptGeneration: UInt64 = 0
    @ObservationIgnored var collabGeneration: UInt64 = 0
    @ObservationIgnored var activeAccountScope: String = ""
    @ObservationIgnored private var feedbackClearTask: Task<Void, Never>?

    let defaults: AirTTYPreferences

    public init(defaults: AirTTYPreferences) {
        self.defaults = defaults
    }

    public var selectedTeam: TeamSummary? {
        guard let id = selectedTeamID else { return teams.first }
        return teams.first(where: { $0.id == id }) ?? teams.first
    }

    public var healthyRelayCount: Int { relays.filter(\.healthy).count }

    /// Activates per-account preference scoping for preferred relay region.
    public func activateAccountScope(_ scopeKey: String) {
        activeAccountScope = scopeKey
        guard !scopeKey.isEmpty else {
            preferredRelayRegionCode = nil
            return
        }
        let saved = defaults.string(forKey: Self.relayPrefKeyPrefix + scopeKey)
        preferredRelayRegionCode = saved.flatMap { Self.isValidRegionCode($0) ? $0 : nil }
    }

    /// Wipes ALL demo or previous-account M5 state immediately on logout or account switch.
    public func clearForLogout() {
        sessionGeneration &+= 1
        teamGeneration &+= 1
        auditGeneration &+= 1
        verifyGeneration &+= 1
        transcriptGeneration &+= 1
        collabGeneration &+= 1
        feedbackClearTask?.cancel()
        feedbackClearTask = nil
        activeAccountScope = ""

        teams = []
        selectedTeamID = nil
        members = []
        auditEntries = []
        auditNextBeforeSeq = 0
        auditActionFilter = ""
        auditActorFilter = ""
        auditVerification = .idle
        relays = []
        preferredRelayRegionCode = nil
        connectors = []
        sharePoliciesByID = [:]
        revokedShareIDs = []
        sessionShareIDMap = [:]
        activeTranscriptTarget = nil
        activeCollabSheetTarget = nil
        transcriptsBySessionID = [:]
        transcriptFilter = .all
        transcriptIsPreM5 = false
        isLoadingGovernance = false
        isLoadingAudit = false
        isLoadingMoreAudit = false
        isLoadingTranscript = false
        isUpdatingShareCollab = false
        isServerPreM5 = false
        requiresTeamLicense = false
        licenseHintMessage = ""
        feedbackMessage = ""
        lastError = ""
    }

    // MARK: - Fail-Closed Collaborative Share Guards (Invariant N8)

    public func bindSession(_ sessionId: String, toShareID shareId: String?) {
        let cleanSession = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSession.isEmpty else { return }
        if let raw = shareId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            sessionShareIDMap[cleanSession] = raw
        } else {
            sessionShareIDMap.removeValue(forKey: cleanSession)
        }
    }

    public func shareID(forSessionID sessionId: String) -> String? {
        sessionShareIDMap[sessionId.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    /// Pure fail-closed PTY input guard: non-shared sessions allow input (`nil`/empty `shareID`);
    /// any shared session with missing policy, revoked `410` status, `readonlySpectate`,
    /// or `collabApprove` (N8: raw PTY input is never delegated) returns `false`.
    public func canSendPTYInput(forShareID shareID: String?) -> Bool {
        guard let raw = shareID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        guard !revokedShareIDs.contains(raw), let policy = sharePoliciesByID[raw] else {
            return false
        }
        return policy.effectiveAllowsPTYInput
    }

    /// Pure fail-closed approval guard enforcing `readonlySpectate` lock and N8 Tier C lock.
    public func canSubmitApproval(forShareID shareID: String?, tier: CanonicalPolicyTier) -> Bool {
        guard let raw = shareID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        guard tier != .tierCEscalate else { return false }
        guard !revokedShareIDs.contains(raw), let policy = sharePoliciesByID[raw] else {
            return false
        }
        switch policy.mode {
        case .readonlySpectate:
            return false
        case .collabApprove:
            switch tier {
            case .tierAAuto: return policy.effectiveAllowsTierA
            case .tierBAsk: return policy.effectiveAllowsTierB
            case .tierCEscalate: return false
            }
        }
    }

    // MARK: - Transcript Storage & Sanitization (D4 Read-Only)

    public func applyTranscriptResponse(_ response: StructuredTranscriptResponse) {
        let sanitizedEntries = response.entries.map { $0.sanitized() }
        let overflowed = sanitizedEntries.count > Self.maxCachedTranscriptEntries
        let bounded = overflowed
            ? Array(sanitizedEntries.suffix(Self.maxCachedTranscriptEntries))
            : sanitizedEntries
        let cleanTransport = StructuredTranscriptSanitizer.sanitize(
            response.transport, preserveNewlines: false, maxBytes: 64
        )
        transcriptsBySessionID[response.sessionId] = StructuredTranscriptResponse(
            sessionId: response.sessionId,
            transport: cleanTransport,
            nextSeq: response.nextSeq,
            truncated: response.truncated || overflowed,
            entries: bounded
        )
    }

    public func filteredTranscriptEntries(
        for sessionId: String,
        filter: TranscriptFilterMode? = nil
    ) -> [StructuredTranscriptEntry] {
        let mode = filter ?? transcriptFilter
        guard let resp = transcriptsBySessionID[sessionId] else { return [] }
        return resp.entries.filter { mode.matches($0.kind) }
    }

    /// Produces defense-in-depth redacted plain text suitable for multi-entry clipboard export
    /// without re-clamping the joined transcript down to a single-entry 4 KiB window.
    public func redactedCopyText(for sessionId: String, filter: TranscriptFilterMode? = nil) -> String {
        let joined = filteredTranscriptEntries(for: sessionId, filter: filter).map { entry in
            let safe = entry.sanitized()
            let header = "#\(safe.seq) [\(safe.kind.rawValue)] \(safe.title)"
            return safe.bodyRedacted.isEmpty ? header : "\(header)\n\(safe.bodyRedacted)"
        }.joined(separator: "\n\n")
        return StructuredTranscriptSanitizer.clampUTF8(joined, maxBytes: Self.maxExportTranscriptUTF8Bytes)
    }

    public func refreshTranscript(
        sessionId: String,
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) async {
        guard let bundle = authBundle else {
            transcriptIsPreM5 = false
            if isDemoMode && transcriptsBySessionID[sessionId] == nil {
                applyTranscriptResponse(Self.makeDemoTranscript(sessionId: sessionId))
            }
            return
        }
        transcriptGeneration &+= 1
        let sGen = sessionGeneration
        let tGen = transcriptGeneration
        isLoadingTranscript = true
        defer { if sessionGeneration == sGen && transcriptGeneration == tGen { isLoadingTranscript = false } }
        do {
            let response = try await apiClient.fetchSessionTranscript(
                serverURL: bundle.serverUrl, accessToken: bundle.accessToken, sessionId: sessionId
            )
            guard !Task.isCancelled, sessionGeneration == sGen, transcriptGeneration == tGen else { return }
            transcriptIsPreM5 = false
            applyTranscriptResponse(response)
            lastError = ""
        } catch TeamGovernanceAPIError.endpointNotSupported {
            guard !Task.isCancelled, sessionGeneration == sGen, transcriptGeneration == tGen else { return }
            transcriptIsPreM5 = true
            lastError = ""
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, transcriptGeneration == tGen else { return }
            lastError = TeamGovernanceAPIError.friendlyMessage(for: error)
        }
    }

    func showTransientFeedback(_ message: String) {
        feedbackMessage = message
        feedbackClearTask?.cancel()
        feedbackClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled, let self, self.feedbackMessage == message else { return }
            self.feedbackMessage = ""
        }
    }

    public static func isValidRegionCode(_ code: String) -> Bool {
        let bytes = Array(code.utf8)
        guard (2...48).contains(bytes.count) else { return false }
        return bytes.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }
}
