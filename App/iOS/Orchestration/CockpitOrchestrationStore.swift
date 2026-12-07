import CryptoKit
import Foundation
import Observation
import SSHMonCore
import SSHMonShared

/// Identifiable payload presenting the `NodeDispatchScore` breakdown sheet for a single host.
public struct NodeScoreSheetSelection: Identifiable, Equatable, Sendable {
    public var id: UUID { hostID }
    public let hostID: UUID
    public let hostName: String
    public let result: NodeScoreResult
    public let requireGpu: Bool
}

/// Pure `@Observable` store coordinating M4 iOS/iPadOS `DecisionGate` signing, cross-machine
/// `DAGRunRecord` progress, read-only `AIOpsDiagnosticCard` triage, `HandoffSuggestion` banners,
/// and `NodeDispatchScore` rankings for the `节点` tab.
@Observable
@MainActor
public final class CockpitOrchestrationStore {
    public internal(set) var pendingGates: [DecisionGateRecord] = []
    public internal(set) var dagRuns: [DAGRunRecord] = []
    public internal(set) var aiopsCards: [AIOpsDiagnosticCard] = []
    public internal(set) var handoffSuggestion: HandoffSuggestion?
    public internal(set) var nodeScoresByHostID: [UUID: NodeScoreResult] = [:]
    public internal(set) var rankedNodeScores: [NodeScoreResult] = []
    public var requireGpuScoring: Bool = false
    public var isHandoffBannerDismissed: Bool = false

    public private(set) var isRefreshing: Bool = false
    public private(set) var submittingGateIDs: Set<String> = []
    public var selectedDAGRun: DAGRunRecord?
    public var selectedAIOpsCard: AIOpsDiagnosticCard?
    public var selectedScoreSheet: NodeScoreSheetSelection?
    public var highlightedGateID: String?
    public var feedbackMessage: String = ""
    public var lastError: String = ""

    @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var feedbackClearTask: Task<Void, Never>?
    @ObservationIgnored private var sessionGeneration: UInt64 = 0

    public init() {}

    public var inboxBadgeCount: Int { pendingGates.count }
    public var activeDAGRunCount: Int { dagRuns.filter { !$0.status.isTerminal }.count }
    public var visibleHandoffSuggestion: HandoffSuggestion? { isHandoffBannerDismissed ? nil : handoffSuggestion }

    public func cancelTasks() {
        activeRefreshTask?.cancel(); activeRefreshTask = nil
        feedbackClearTask?.cancel(); feedbackClearTask = nil
    }

    /// Wipes all demo or previous-account orchestration state on login switch or logout.
    public func clearForLogout() {
        sessionGeneration &+= 1
        cancelTasks()
        isRefreshing = false
        pendingGates = []
        dagRuns = []
        aiopsCards = []
        handoffSuggestion = nil
        nodeScoresByHostID = [:]
        rankedNodeScores = []
        requireGpuScoring = false
        isHandoffBannerDismissed = false
        submittingGateIDs = []
        selectedDAGRun = nil
        selectedAIOpsCard = nil
        selectedScoreSheet = nil
        highlightedGateID = nil
        feedbackMessage = ""
        lastError = ""
    }

    public func refreshPending(
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) async {
        pruneExpiredGates()
        guard let bundle = authBundle else {
            if isDemoMode && pendingGates.isEmpty && dagRuns.isEmpty && aiopsCards.isEmpty {
                loadDemoData()
            }
            return
        }
        if let existing = activeRefreshTask {
            await existing.value
            return
        }
        let generation = sessionGeneration
        let task = Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.isRefreshing = true
            defer {
                if self.sessionGeneration == generation {
                    self.isRefreshing = false
                    self.activeRefreshTask = nil
                }
            }
            do {
                let response = try await apiClient.fetchPendingDecisionGates(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken
                )
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                self.pendingGates = response.gates
                    .filter { $0.status == .pending && ($0.expiresAtUnixMs <= 0 || $0.expiresAtUnixMs > nowMs) }
                    .sorted { $0.expiresAtUnixMs < $1.expiresAtUnixMs }
                if !response.runs.isEmpty {
                    self.dagRuns = response.runs.sorted { $0.updatedAtUnixMs > $1.updatedAtUnixMs }
                    if let current = self.selectedDAGRun,
                       let updated = self.dagRuns.first(where: { $0.id == current.id }) {
                        self.selectedDAGRun = updated
                    }
                }
                if !response.aiopsCards.isEmpty {
                    self.aiopsCards = response.aiopsCards.sorted { $0.createdAtUnixMs > $1.createdAtUnixMs }
                    if let current = self.selectedAIOpsCard,
                       let updated = self.aiopsCards.first(where: { $0.id == current.id }) {
                        self.selectedAIOpsCard = updated
                    }
                }
                self.lastError = ""
            } catch MobileAPIError.endpointMissing {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.lastError = ""
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            }
        }
        activeRefreshTask = task
        await task.value
    }

    public func pruneExpiredGates(now: Date = Date()) {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        pendingGates.removeAll { gate in
            gate.status != .pending || (gate.expiresAtUnixMs > 0 && gate.expiresAtUnixMs <= nowMs)
        }
        if let highlighted = highlightedGateID, !pendingGates.contains(where: { $0.id == highlighted }) {
            highlightedGateID = nil
        }
    }

    /// Applies a `POST /api/v1/gates/{id}/decide` response, evicting stale `409`/`410` gates cleanly.
    @discardableResult
    public func applyGateDecisionResult(
        _ result: CockpitDecisionHTTPResult,
        gateID: String,
        allow: Bool
    ) -> Bool {
        switch result {
        case .accepted:
            removeGate(id: gateID)
            lastError = ""
            showTransientFeedback(
                allow
                    ? String(localized: "已签名放行该决策门。")
                    : String(localized: "已签名拒绝该决策门。")
            )
            return true
        case .conflictAlreadyResolved:
            removeGate(id: gateID)
            lastError = ""
            showTransientFeedback(String(localized: "该决策门已在其他设备处理，已自动清理。"))
            return true
        case .goneExpired:
            removeGate(id: gateID)
            lastError = ""
            showTransientFeedback(String(localized: "该决策门已超时过期，已自动清理。"))
            return true
        case .rejected(_, let message):
            lastError = message
            return false
        }
    }

    @discardableResult
    public func submitGateDecision(
        for gate: DecisionGateRecord,
        allow: Bool,
        selectedOption: String = "",
        reason: String? = nil,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        apiClient: MobileServerAPIClient,
        privateKey: Curve25519.Signing.PrivateKey? = nil,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL()
    ) async -> Bool {
        guard MobileServerAPIClient.sanitizeGatePathID(gate.id) != nil else {
            lastError = String(localized: "无效的决策门 ID。")
            return false
        }
        guard !submittingGateIDs.contains(gate.id) else { return false }
        let generation = sessionGeneration
        submittingGateIDs.insert(gate.id)
        defer { if sessionGeneration == generation { submittingGateIDs.remove(gate.id) } }

        let isAuthenticated = authBundle != nil
        if isAuthenticated && gate.nonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastError = String(localized: "决策门凭证（nonce）尚未同步完成，请下拉刷新后重试。")
            return false
        }

        let trimmedDevice = deviceNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let actorID = !trimmedDevice.isEmpty
            ? trimmedDevice
            : (isAuthenticated ? "" : MobileKeychainStore.shared.readOrCreateDeviceMachineID())

        let signedPayload: SignedDecisionGatePayload
        do {
            signedPayload = try DecisionGateSigner.signDecision(
                gate: gate,
                allow: allow,
                selectedOption: selectedOption,
                actorDeviceID: actorID,
                reason: reason,
                privateKey: privateKey,
                requireRegisteredIdentity: isAuthenticated,
                stateDirectory: stateDirectory
            )
        } catch {
            lastError = error.localizedDescription
            return false
        }

        guard let bundle = authBundle else {
            markLocalDAGNodeAfterGate(gate: gate, allow: allow)
            return applyGateDecisionResult(.accepted, gateID: gate.id, allow: allow)
        }

        do {
            let result = try await apiClient.decideDecisionGate(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                gateID: gate.id,
                payload: signedPayload
            )
            guard sessionGeneration == generation else { return false }
            if result == .accepted { markLocalDAGNodeAfterGate(gate: gate, allow: allow) }
            return applyGateDecisionResult(result, gateID: gate.id, allow: allow)
        } catch {
            guard sessionGeneration == generation else { return false }
            lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            return false
        }
    }

    public func presentGate(id: String) {
        guard MobileServerAPIClient.sanitizeGatePathID(id) != nil else { return }
        highlightedGateID = id
    }

    public func presentAIOpsCard(id: String) {
        guard MobileServerAPIClient.sanitizeGatePathID(id) != nil else { return }
        if let match = aiopsCards.first(where: { $0.id == id || $0.incidentId == id }) {
            selectedAIOpsCard = match
        }
    }

    public func dismissHandoffBanner() {
        isHandoffBannerDismissed = true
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

    private func removeGate(id: String) {
        pendingGates.removeAll { $0.id == id }
        if highlightedGateID == id { highlightedGateID = nil }
    }

    private func markLocalDAGNodeAfterGate(gate: DecisionGateRecord, allow: Bool) {
        guard let rIdx = dagRuns.firstIndex(where: { $0.id == gate.runId }) else { return }
        if let nodeId = gate.nodeId,
           let nIdx = dagRuns[rIdx].nodes.firstIndex(where: { $0.id == nodeId }) {
            dagRuns[rIdx].nodes[nIdx].status = allow ? .running : .failed
        }
        if !allow {
            dagRuns[rIdx].status = .needsAttention
        } else if dagRuns[rIdx].status == .waitingGate {
            dagRuns[rIdx].status = .running
        }
        if selectedDAGRun?.id == gate.runId {
            selectedDAGRun = dagRuns[rIdx]
        }
    }
}
