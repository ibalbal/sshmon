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
            UserDefaults.standard.set(autoApprovalPreset.rawValue, forKey: Self.presetDefaultsKey)
        }
    }

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var feedbackClearTask: Task<Void, Never>?

    public init() {
        if let saved = UserDefaults.standard.string(forKey: Self.presetDefaultsKey),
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
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let response = try await apiClient.fetchCockpitInboxPending(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken
            )
            guard !Task.isCancelled else { return }
            let now = Date()
            pendingApprovals = response.approvals
                .filter { $0.status == .pending && !$0.isExpired(at: now) }
                .sorted { lhs, rhs in
                    if lhs.isHighRisk != rhs.isHighRisk { return lhs.isHighRisk && !rhs.isHighRisk }
                    return lhs.expiresAtUnixMs < rhs.expiresAtUnixMs
                }
            recentEvents = response.events
            if !response.autopilotSummaries.isEmpty {
                autopilotSummaries = response.autopilotSummaries.sorted { $0.updatedAt > $1.updatedAt }
            }
            autoApprovedAuditCount = max(0, response.autoApprovedCount)
            if let activeDetail = selectedApprovalForDetail,
               let updated = pendingApprovals.first(where: { $0.id == activeDetail.id }) {
                selectedApprovalForDetail = updated
            }
            lastError = ""
        } catch MobileAPIError.endpointMissing {
            lastError = ""
        } catch {
            guard !Task.isCancelled else { return }
            lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
        }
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
        guard !submittingApprovalIDs.contains(item.id) else { return false }
        submittingApprovalIDs.insert(item.id)
        defer { submittingApprovalIDs.remove(item.id) }

        let actorID = deviceNodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MobileKeychainStore.shared.readOrCreateDeviceMachineID()
            : deviceNodeID

        let signedPayload: SignedApprovalDecisionPayload
        do {
            signedPayload = try ApprovalDecisionSigner.signDecision(
                approvalID: item.id,
                allow: allow,
                requestedScope: requestedScope,
                policyTier: item.policyTier,
                riskLevel: item.riskLevel,
                nonce: item.nonce,
                actorDeviceID: actorID,
                reason: reason,
                privateKey: privateKey
            )
        } catch {
            lastError = "Ed25519 审批签名失败：\(error.localizedDescription)"
            return false
        }

        guard let bundle = authBundle else {
            return applyDecisionResult(.accepted, approvalID: item.id, allow: allow)
        }

        do {
            let result = try await apiClient.decideApproval(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                approvalID: item.id,
                payload: signedPayload
            )
            return applyDecisionResult(result, approvalID: item.id, allow: allow)
        } catch {
            lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            return false
        }
    }

    /// Handles a lock-screen actionable notification reply/approve/deny even before inbox hydration.
    /// Defense-in-depth: rejects non-foreground `allow: true` for `AI_APPROVAL_HIGH_RISK` routes!
    @discardableResult
    public func handleQuickNotificationDecision(
        route: CockpitNotificationRoute,
        allow: Bool,
        reason: String? = nil,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        apiClient: MobileServerAPIClient
    ) async -> Bool {
        guard let approvalID = route.approvalID, !approvalID.isEmpty else { return false }
        if allow && route.isHighRisk {
            presentApprovalFromRoute(route)
            return false
        }
        let item = pendingApprovals.first(where: { $0.id == approvalID })
            ?? makeApprovalItem(from: route, approvalID: approvalID)
        return await submitDecision(
            for: item,
            allow: allow,
            requestedScope: .once,
            reason: reason,
            authBundle: authBundle,
            deviceNodeID: deviceNodeID,
            apiClient: apiClient
        )
    }

    public func presentApprovalFromRoute(_ route: CockpitNotificationRoute) {
        guard let approvalID = route.approvalID, !approvalID.isEmpty else { return }
        if let existing = pendingApprovals.first(where: { $0.id == approvalID }) {
            selectedApprovalForDetail = existing
            return
        }
        let placeholder = makeApprovalItem(from: route, approvalID: approvalID)
        pendingApprovals.insert(placeholder, at: 0)
        selectedApprovalForDetail = placeholder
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

    private func removeApproval(id: String) {
        pendingApprovals.removeAll { $0.id == id }
        if selectedApprovalForDetail?.id == id { selectedApprovalForDetail = nil }
        if quickReplyTarget?.id == id { quickReplyTarget = nil }
    }

    private func makeApprovalItem(from route: CockpitNotificationRoute, approvalID: String) -> CockpitApprovalItem {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return CockpitApprovalItem(
            id: approvalID,
            sessionID: route.sessionID ?? "",
            nodeID: route.nodeID ?? "",
            nodeName: (route.nodeID?.isEmpty == false) ? (route.nodeID ?? "This Mac") : "This Mac",
            toolName: route.toolName ?? "shell",
            commandPreviewRedacted: route.commandPreviewRedacted ?? "正在同步脱敏命令全文，请下拉刷新或核对终端会话。",
            riskLevel: route.riskLevel ?? (route.isHighRisk ? .high : .medium),
            policyTier: route.policyTier ?? (route.isHighRisk ? .tierCEscalate : .tierBAsk),
            nonce: route.nonce ?? "",
            status: .pending,
            createdAtUnixMs: nowMs,
            expiresAtUnixMs: route.expiresAtUnixMs ?? (nowMs + 300_000)
        )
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
