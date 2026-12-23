import CryptoKit
import Foundation
import Observation
import SSHMonCore
import SSHMonShared

/// Pure `@Observable` store managing the iPhone Cockpit inbox:
/// pending Tier B/C Agent approvals (Ed25519 signed), Autopilot acceptance summaries,
/// one-sentence goal dispatch, and tiered auto-approval preset display (`strict | balanced`).
@Observable
@MainActor
public final class CockpitInboxStore {
    private static let presetDefaultsKey = "ios.cockpit.autoApprovalPreset.v1"

    public internal(set) var pendingApprovals: [CockpitApprovalItem] = []
    public internal(set) var autopilotSummaries: [CockpitAutopilotSummary] = []
    public private(set) var recentEvents: [CanonicalAgentEvent] = []
    public internal(set) var autoApprovedAuditCount: Int = 0
    public private(set) var isRefreshing: Bool = false
    public internal(set) var isDispatchingAutopilot: Bool = false
    public private(set) var submittingApprovalIDs: Set<String> = []
    public var autopilotPromptDraft: String = ""
    public var selectedApprovalForDetail: CockpitApprovalItem?
    public var selectedAutopilotForDiff: CockpitAutopilotSummary?
    public var quickReplyTarget: CockpitApprovalItem?
    public var feedbackMessage: String = ""
    public var lastError: String = ""

    public var autoApprovalPreset: CockpitAutoApprovalPreset = .balanced {
        didSet {
            dataRoot.defaults.set(autoApprovalPreset.rawValue, forKey: Self.presetDefaultsKey)
        }
    }

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var feedbackClearTask: Task<Void, Never>?

    let dataRoot: AirTTYDataRoot

    public init(dataRoot: AirTTYDataRoot) {
        self.dataRoot = dataRoot
        if let saved = dataRoot.defaults.string(forKey: Self.presetDefaultsKey),
           let parsed = CockpitAutoApprovalPreset(rawValue: saved) {
            autoApprovalPreset = parsed
        }
    }

    public var actionableSummaryCount: Int {
        autopilotSummaries.filter(\.isActionable).count
    }

    public var inboxBadgeCount: Int {
        pendingApprovals.count + actionableSummaryCount
    }

    public var highRiskPendingCount: Int {
        pendingApprovals.filter(\.isHighRisk).count
    }

    public func cancelTasks() {
        refreshTask?.cancel()
        refreshTask = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        feedbackClearTask?.cancel()
        feedbackClearTask = nil
    }

    public func clearForLogout() {
        cancelTasks()
        pendingApprovals = []
        autopilotSummaries = []
        recentEvents = []
        autoApprovedAuditCount = 0
        selectedApprovalForDetail = nil
        selectedAutopilotForDiff = nil
        quickReplyTarget = nil
        lastError = ""
        feedbackMessage = ""
    }

    public func scheduleRefresh(
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshPending(authBundle: authBundle, isDemoMode: isDemoMode, apiClient: apiClient)
        }
    }

    public func refreshPending(
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) async {
        pruneExpiredApprovals()
        guard let bundle = authBundle else {
            if isDemoMode && pendingApprovals.isEmpty && autopilotSummaries.isEmpty {
                loadDemoData()
            }
            return
        }
        if let existing = activeRefreshTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRefreshing = true
            defer {
                self.isRefreshing = false
                self.activeRefreshTask = nil
            }
            do {
                let response = try await apiClient.fetchCockpitInboxPending(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken
                )
                guard !Task.isCancelled else { return }
                let now = Date()
                self.pendingApprovals = response.approvals
                    .filter { $0.status == .pending && !$0.isExpired(at: now) }
                    .sorted { lhs, rhs in
                        if lhs.isHighRisk != rhs.isHighRisk { return lhs.isHighRisk && !rhs.isHighRisk }
                        return lhs.expiresAtUnixMs < rhs.expiresAtUnixMs
                    }
                self.recentEvents = response.events
                if !response.autopilotSummaries.isEmpty {
                    self.autopilotSummaries = response.autopilotSummaries.sorted { $0.updatedAt > $1.updatedAt }
                }
                self.autoApprovedAuditCount = max(0, response.autoApprovedCount)
                if let activeDetail = self.selectedApprovalForDetail,
                   let updated = self.pendingApprovals.first(where: { $0.id == activeDetail.id }) {
                    self.selectedApprovalForDetail = updated
                }
                self.lastError = ""
            } catch MobileAPIError.endpointMissing {
                self.lastError = ""
            } catch {
                guard !Task.isCancelled else { return }
                self.lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            }
        }
        activeRefreshTask = task
        await task.value
    }

    public func pruneExpiredApprovals(now: Date = Date()) {
        pendingApprovals.removeAll { $0.status != .pending || $0.isExpired(at: now) }
        if let active = selectedApprovalForDetail, active.isExpired(at: now) {
            selectedApprovalForDetail = nil
            showTransientFeedback("该审批已超时过期并自动移除。")
        }
    }

    /// Applies a `POST /api/v1/approvals/{id}/decide` response cleanly, removing stale `409`/`410` cards.
    @discardableResult
    public func applyDecisionResult(
        _ result: CockpitDecisionHTTPResult,
        approvalID: String,
        allow: Bool
    ) -> Bool {
        switch result {
        case .accepted:
            removeApproval(id: approvalID)
            lastError = ""
            showTransientFeedback(allow ? "已签名并允许本次执行。" : "已签名拒绝该请求。")
            return true
        case .conflictAlreadyResolved:
            removeApproval(id: approvalID)
            lastError = ""
            showTransientFeedback("该审批已在其他设备处理，已自动清理。")
            return true
        case .goneExpired:
            removeApproval(id: approvalID)
            lastError = ""
            showTransientFeedback("该审批已超时过期，已自动清理。")
            return true
        case .rejected(_, let message):
            lastError = message
            return false
        }
    }

    @discardableResult
    public func submitDecision(
        for item: CockpitApprovalItem,
        allow: Bool,
        requestedScope: CanonicalApprovalScope = .once,
        reason: String? = nil,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        apiClient: MobileServerAPIClient,
        privateKey: Curve25519.Signing.PrivateKey? = nil
    ) async -> Bool {
        let cleanID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !submittingApprovalIDs.contains(cleanID) else { return false }
        submittingApprovalIDs.insert(cleanID)
        defer { submittingApprovalIDs.remove(cleanID) }

        let isAuthenticated = authBundle != nil
        let cleanNonce = item.nonce.trimmingCharacters(in: .whitespacesAndNewlines)
        if isAuthenticated && cleanNonce.isEmpty {
            lastError = "审批凭证（nonce）尚未同步完成，请下拉刷新后重试。"
            return false
        }

        let trimmedDevice = deviceNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let actorID = !trimmedDevice.isEmpty
            ? trimmedDevice
            : (isAuthenticated ? "" : MobileKeychainStore.shared.readOrCreateDeviceMachineID())

        let signedPayload: SignedApprovalDecisionPayload
        do {
            signedPayload = try ApprovalDecisionSigner.signDecision(
                approvalID: cleanID,
                allow: allow,
                requestedScope: requestedScope,
                policyTier: item.policyTier,
                riskLevel: item.riskLevel,
                nonce: cleanNonce,
                actorDeviceID: actorID,
                reason: reason,
                privateKey: privateKey,
                requireRegisteredIdentity: isAuthenticated,
                stateDirectory: dataRoot.mobileMeshDirectory
            )
        } catch {
            lastError = error.localizedDescription
            return false
        }

        guard let bundle = authBundle else {
            return applyDecisionResult(.accepted, approvalID: cleanID, allow: allow)
        }

        do {
            let result = try await apiClient.decideApproval(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                approvalID: cleanID,
                payload: signedPayload
            )
            return applyDecisionResult(result, approvalID: cleanID, allow: allow)
        } catch {
            lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            return false
        }
    }

    #if DEBUG
    public func configureForTesting(
        approvals: [CockpitApprovalItem] = [],
        summaries: [CockpitAutopilotSummary] = []
    ) {
        pendingApprovals = approvals
        autopilotSummaries = summaries
        lastError = ""
        feedbackMessage = ""
    }
    #endif

    func removeApproval(id: String) {
        pendingApprovals.removeAll { $0.id == id }
        if selectedApprovalForDetail?.id == id { selectedApprovalForDetail = nil }
        if quickReplyTarget?.id == id { quickReplyTarget = nil }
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
}
