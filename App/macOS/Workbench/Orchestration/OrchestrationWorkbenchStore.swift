import SSHMonShared
import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Shared backend and in-flight mutations. Each window keeps its own navigation and confirmation targets.
@MainActor
@Observable
final class OrchestrationWorkbenchStore {
    let defaults: AirTTYPreferences?
    let nowMs: () -> Int64
    let backend: OrchestrationBackend
    var resolvingGateIDs: Set<String> = []
    var cancelingRunIDs: Set<String> = []
    var savingBotIDs: Set<String> = []

    init(
        backend: OrchestrationBackend,
        defaults: AirTTYPreferences?,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.backend = backend
        self.defaults = defaults
        self.nowMs = nowMs
    }

    func makePanel() -> OrchestrationPanelState { OrchestrationPanelState(data: self) }
}

/// Pure `@MainActor @Observable` store managing M4 cross-machine DAG orchestration,
/// Ed25519 `DecisionGate` signing, weighted `NodeDispatchScore` + 30s pressure warnings,
/// Hot Handoff preparation, and fail-closed read-only AIOps triage bots.
@MainActor
@Observable
final class OrchestrationPanelState {
    static let entryPlacementDefaultsKey = "workbench.orchestration.entryPlacement.v1"
    static let maxPersonaMarkdownBytes = 64 * 1024
    static let layoutConfig = DAGLayoutConfiguration(
        nodeWidth: 204, nodeHeight: 82, horizontalSpacing: 76, verticalSpacing: 26, canvasPadding: 32
    )

    let data: OrchestrationWorkbenchStore
    @ObservationIgnored fileprivate var refreshGeneration: UInt64 = 0
    var isLoading = false
    var runs: [DAGRunRecord] = []
    var bots: [AIOpsBotConfig] = []
    var incidents: [AIOpsIncidentRecord] = []
    @ObservationIgnored private var scoreGeneration: UInt64 = 0

    // N4 Entrypoint & presentation state (defaults strictly to collapsed at sidebar bottom)
    var entryPlacement: OrchestrationEntryPlacement {
        didSet {
            data.defaults?.set(entryPlacement.rawValue, forKey: Self.entryPlacementDefaultsKey)
            if entryPlacement == .sidebarBottomCollapsed { topbarPopoverPresented = false }
        }
    }
    var sidebarSectionExpanded = false
    var topbarPopoverPresented = false
    var workspaceSheetPresented = false
    var activeDestination: OrchestrationDestination = .dagCanvas
    var handoffSheetPresented = false

    // DAG runs & layout
    var selectedRunID: String?
    var selectedNodeID: String?
    var showLineagePanel = true

    // Node dispatch scoring & 30s sustained pressure warnings
    var requireGpu = false
    var nodeInputs: [NodeScoreInput] = []
    var rankedScores: [NodeScoreResult] = []
    var dismissedPressureNodeIDs: Set<String> = []

    // Hot handoff recommendation & bundle state
    var batteryPercent: Int? = nil
    var onACPower = true
    var activeRunMinutes = 0
    var dismissedHandoffKey: String? = nil
    var selectedEnvHintKeys: Set<String> = ["NODE_ENV", "GOFLAGS", "SWIFT_BUILD_FLAGS"]
    var suspendLocalOnHandoff = false
    var lastHandoffPackage: HandoffPackage?
    var isPreparingHandoff = false

    // Read-only AIOps bots & dual-gate enforcement
    var allowReadOnlyTriageAgent = false
    var policySigned = false
    var selectedBotID: String?
    var manualCommandDraft = "df -h"
    var soulMarkdown = OrchestrationDemoFixtures.defaultSoulMarkdown {
        didSet {
            let clamped = Self.clampUTF8(soulMarkdown, maxBytes: Self.maxPersonaMarkdownBytes)
            if clamped != soulMarkdown { soulMarkdown = clamped }
        }
    }
    var memoryMarkdown = OrchestrationDemoFixtures.defaultMemoryMarkdown {
        didSet {
            let clamped = Self.clampUTF8(memoryMarkdown, maxBytes: Self.maxPersonaMarkdownBytes)
            if clamped != memoryMarkdown { memoryMarkdown = clamped }
        }
    }
    var isRunningTriage = false
    var isConfirmingFixApproval = false
    var pendingFixApproval: PendingAIOpsFixApproval?
    var pastedFixCommandsCount = 0

    // General status
    var hasLoaded = false
    var lastError: String?
    var statusNotice: String?

    @ObservationIgnored var onDrillNodeTerminal: ((_ nodeLabel: String, _ branch: String?) -> Void)?
    @ObservationIgnored var onSleepOldestIdleWorktree: (() -> Void)?
    @ObservationIgnored var onPauseNextDAGWave: ((_ runID: String) -> Void)?
    @ObservationIgnored var captureActiveWriteTarget: (@MainActor () -> TerminalWriteTarget?)?
    @ObservationIgnored var onPasteFixToBoundTarget: (@MainActor (_ command: String, _ target: TerminalWriteTarget) async -> TerminalDeliveryResult)?
    @ObservationIgnored var onOpenMeshPolicySettings: (() -> Void)?
    @ObservationIgnored var readAllowReadOnlyTriagePolicy: (() -> Bool)?

    var isMASBuild: Bool { data.backend.isMASBuild }
    var isDemo: Bool { data.backend.isDemo }

    init(data: OrchestrationWorkbenchStore) {
        self.data = data
        if let raw = data.defaults?.string(forKey: Self.entryPlacementDefaultsKey),
           let parsed = OrchestrationEntryPlacement(rawValue: raw) {
            self.entryPlacement = parsed
        } else {
            self.entryPlacement = OrchestrationEntryPlacement.defaultPlacement
        }
        if data.backend.isDemo {
            let now = data.nowMs()
            runs = OrchestrationDemoFixtures.makeRuns(nowMs: now)
            bots = OrchestrationDemoFixtures.makeBots()
            incidents = OrchestrationDemoFixtures.makeIncidents(nowMs: now)
            self.selectedRunID = runs.first?.id
            self.selectedNodeID = runs.first?.nodes.first(where: { $0.status == .waitingGate || $0.status == .running })?.id
            self.nodeInputs = OrchestrationDemoFixtures.makeNodeInputs()
            self.rankedScores = NodeDispatchScorer.rank(self.nodeInputs, requireGpu: false)
            self.selectedBotID = bots.first?.id
            self.hasLoaded = true
        }
    }

    // MARK: - Derived State

    var selectedRun: DAGRunRecord? {
        runs.first { $0.id == selectedRunID } ?? runs.first
    }

    var currentLayout: Result<DAGLayoutResult, DAGLayoutError> {
        guard let run = selectedRun else {
            return .success(DAGLayoutResult(waves: [], nodes: [], edges: [], contentSize: DAGSize(width: 0, height: 0)))
        }
        return DAGLayoutEngine.compute(records: run.nodes, configuration: Self.layoutConfig)
    }

    var selectedNode: DAGNodeRecord? {
        guard let run = selectedRun else { return nil }
        return run.nodes.first { $0.id == selectedNodeID } ?? run.nodes.first
    }

    var runningDAGCount: Int {
        runs.filter { !$0.status.isTerminal && $0.status != .pending }.count
    }

    var pendingGates: [DecisionGateRecord] {
        let now = data.nowMs()
        return runs.flatMap(\.gates).filter { $0.status == .pending && ($0.expiresAtUnixMs == 0 || $0.expiresAtUnixMs > now) }
    }

    var sidebarBadgeCount: Int { runningDAGCount + pendingGates.count }
    var diagnosticCards: [AIOpsDiagnosticCard] { incidents.compactMap(\.card) }
    var manualCommandValidation: Result<[String], AIOpsCommandValidationError> {
        AIOpsReadOnlyCommandValidator.validate(manualCommandDraft)
    }

    var activePressureWarnings: [(node: NodeScoreResult, warning: NodePressureWarning)] {
        rankedScores.compactMap { result in
            guard let warning = result.pressureWarning, !dismissedPressureNodeIDs.contains(result.nodeId) else { return nil }
            return (result, warning)
        }
    }

    var handoffSuggestion: HandoffSuggestion? {
        guard !isMASBuild else { return nil }
        let suggestion = HandoffSuggestionEvaluator.evaluate(
            batteryPercent: batteryPercent,
            onACPower: onACPower,
            activeMinutes: activeRunMinutes,
            candidates: rankedScores,
            excludingNodeId: "local-mac",
            preserveOrderOnScoreTie: true
        )
        guard let suggestion else { return nil }
        let key = "\(suggestion.reason.rawValue):\(suggestion.recommendedNodeId)"
        return key == dismissedHandoffKey ? nil : suggestion
    }

    func orderedLineage(for run: DAGRunRecord) -> [WorktreeLineageEntry] {
        let byParent = Dictionary(grouping: run.lineage, by: { $0.parentWorkspaceId ?? "" })
        var ordered: [WorktreeLineageEntry] = []
        var visited = Set<String>()
        func visit(parentID: String) {
            for child in (byParent[parentID] ?? []).sorted(by: { $0.branch < $1.branch })
            where visited.insert(child.workspaceId).inserted {
                ordered.append(child)
                visit(parentID: child.workspaceId)
            }
        }
        visit(parentID: "")
        for entry in run.lineage where visited.insert(entry.workspaceId).inserted { ordered.append(entry) }
        return ordered
    }

    func gate(for node: DAGNodeRecord, in run: DAGRunRecord) -> DecisionGateRecord? {
        if let gateId = node.gateId { return run.gates.first { $0.id == gateId } }
        return run.gates.first { $0.nodeId == node.id && $0.status == .pending }
    }

    // MARK: - Navigation & Placement (N4)

    func toggleEntryPlacement() {
        entryPlacement = entryPlacement == .sidebarBottomCollapsed ? .topbarPopover : .sidebarBottomCollapsed
    }

    func openWorkspace(_ destination: OrchestrationDestination = .dagCanvas) {
        activeDestination = destination
        topbarPopoverPresented = false
        workspaceSheetPresented = true
    }

    func openHandoffSheet() {
        topbarPopoverPresented = false
        handoffSheetPresented = true
    }

    func dismissHandoffSuggestion() {
        guard let current = handoffSuggestion else { return }
        dismissedHandoffKey = "\(current.reason.rawValue):\(current.recommendedNodeId)"
    }

    func dismissPressureWarning(for nodeId: String) {
        dismissedPressureNodeIDs.insert(nodeId)
    }

    // MARK: - DAG, Gate & Scoring Actions

    func refreshAll() async {
        if let readPolicy = readAllowReadOnlyTriagePolicy {
            allowReadOnlyTriageAgent = readPolicy()
        }
        guard !isMASBuild else {
            hasLoaded = true
            rankedScores = NodeDispatchScorer.rank(nodeInputs, requireGpu: requireGpu)
            return
        }
        refreshGeneration &+= 1
        let gen = refreshGeneration
        let gpuSnapshot = requireGpu
        let inputsSnapshot = nodeInputs
        isLoading = true
        lastError = nil
        defer {
            if gen == refreshGeneration {
                isLoading = false
                if !Task.isCancelled {
                    hasLoaded = true
                }
            }
        }
        do {
            let fetchedRuns = try await data.backend.listRuns()
            guard gen == refreshGeneration, !Task.isCancelled else { return }
            let scores = try await data.backend.scoreNodes(gpuSnapshot, inputsSnapshot)
            guard gen == refreshGeneration, !Task.isCancelled else { return }
            let aiops = try await data.backend.listAIOpsBots()
            guard gen == refreshGeneration, !Task.isCancelled else { return }
            runs = fetchedRuns
            if selectedRunID == nil || !fetchedRuns.contains(where: { $0.id == selectedRunID }) {
                selectedRunID = fetchedRuns.first?.id
            }
            if gpuSnapshot == requireGpu {
                rankedScores = scores
            }
            bots = aiops.bots
            incidents = aiops.incidents
            if selectedBotID == nil || !bots.contains(where: { $0.id == selectedBotID }) {
                selectedBotID = bots.first?.id
            }
        } catch {
            if gen == refreshGeneration, !Task.isCancelled {
                lastError = error.localizedDescription
            }
        }
    }

    func updateNodeInputs(_ inputs: [NodeScoreInput]) {
        nodeInputs = inputs
        rankedScores = NodeDispatchScorer.rank(inputs, requireGpu: requireGpu)
    }

    func setRequireGpu(_ required: Bool) async {
        requireGpu = required
        scoreGeneration &+= 1
        let gen = scoreGeneration
        let inputsSnapshot = nodeInputs
        rankedScores = NodeDispatchScorer.rank(inputsSnapshot, requireGpu: required)
        guard !isMASBuild, !isDemo else { return }
        do {
            let ranked = try await data.backend.scoreNodes(required, inputsSnapshot)
            guard gen == scoreGeneration, !Task.isCancelled else { return }
            rankedScores = ranked
        } catch {
            if gen == scoreGeneration, !Task.isCancelled {
                lastError = error.localizedDescription
            }
        }
    }

    func cancelSelectedRun() async {
        guard let run = selectedRun, !run.status.isTerminal else { return }
        guard !isMASBuild else { lastError = "Mac App Store 沙盒版不支持取消远端编排任务。"; return }
        guard !data.cancelingRunIDs.contains(run.id) else { return }
        data.cancelingRunIDs.insert(run.id)
        defer { data.cancelingRunIDs.remove(run.id) }
        do {
            let updated = try await data.backend.cancelRun(run.id)
            if let idx = runs.firstIndex(where: { $0.id == run.id }) {
                runs[idx].status = updated.status
                runs[idx].updatedAtUnixMs = updated.updatedAtUnixMs
            }
            statusNotice = "已取消编排运行 \(run.id)。"
        } catch { lastError = error.localizedDescription }
    }

    /// Resolves a `DecisionGateRecord` with canonical Ed25519 signature, double-submit guard,
    /// local expiry validation, and explicit `409` / `410` HTTP conflict handling.
    @discardableResult
    func resolveGate(
        _ gate: DecisionGateRecord,
        allow: Bool,
        selectedOption: String = "",
        reason: String? = nil
    ) async -> Bool {
        guard !isMASBuild else { lastError = "Mac App Store 沙盒版暂不支持门控签名回传。"; return false }
        guard !data.resolvingGateIDs.contains(gate.id) else { return false }
        let now = data.nowMs()
        guard now > 0 else {
            lastError = "签名载荷校验失败：系统时间戳无效。"
            return false
        }
        guard selectedOption.unicodeScalars.count <= 128, selectedOption.utf8.count <= 256 else {
            lastError = "签名载荷校验失败：选项文本超出长度上限（≤ 128 字符 / 256 字节）。"
            return false
        }
        guard gate.status == .pending else {
            lastError = "该门控已处理（409 冲突），无法重复提交。"
            return false
        }
        if gate.expiresAtUnixMs > 0, now >= gate.expiresAtUnixMs {
            applyGateExpiredLocally(gateId: gate.id)
            lastError = "该门控已超时失效（410 已过期），已按安全默认拒绝。"
            return false
        }
        let signingData: Data
        do {
            signingData = try gate.canonicalSigningData(allow: allow, selectedOption: selectedOption, timestampUnixMs: now)
        } catch let signingError as DecisionGateSigningError {
            lastError = Self.describeSigningError(signingError)
            return false
        } catch {
            lastError = error.localizedDescription
            return false
        }

        data.resolvingGateIDs.insert(gate.id)
        lastError = nil
        defer { data.resolvingGateIDs.remove(gate.id) }
        do {
            let (actorDeviceId, signature) = try await data.backend.signPayload(signingData)
            let req = M4ResolveDecisionGateRequest(
                gateId: gate.id, allow: allow,
                selectedOption: selectedOption.isEmpty ? nil : selectedOption,
                reason: reason?.trimmingCharacters(in: .whitespacesAndNewlines),
                actorDeviceId: actorDeviceId, decidedAtUnixMs: now, decisionSignature: signature
            )
            applyResolvedGateLocally(try await data.backend.resolveDecisionGate(req))
            statusNotice = allow ? "已完成 Ed25519 签名批准：\(gate.id)" : "已拒绝门控：\(gate.id)"
            return true
        } catch let MeshIPCError.apiError(code, message) where code == 409 {
            // Do not assume `.approved` — another peer may have rejected it; re-sync authoritative state.
            let conflict = "门控已被其他终端抢先处理（409）：\(message)"
            do {
                runs = try await data.backend.listRuns()
                lastError = conflict
            } catch {
                lastError = "\(conflict) 刷新失败：\(error.localizedDescription)"
            }
            return false
        } catch let MeshIPCError.apiError(code, message) where code == 410 {
            applyGateExpiredLocally(gateId: gate.id)
            lastError = "门控已过期失效（410）：\(message)"
            return false
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func applyGateExpiredLocally(gateId: String) {
        for rIdx in runs.indices {
            guard let gIdx = runs[rIdx].gates.firstIndex(where: { $0.id == gateId }) else { continue }
            runs[rIdx].gates[gIdx].status = .expired
            if let nodeId = runs[rIdx].gates[gIdx].nodeId,
               let nIdx = runs[rIdx].nodes.firstIndex(where: { $0.id == nodeId }),
               runs[rIdx].nodes[nIdx].status == .waitingGate {
                // Parity with Go mesh/dispatch/dag.go:1135 — expired waiting gate transitions node to `.needsAttention`.
                runs[rIdx].nodes[nIdx].status = .needsAttention
            }
            if !runs[rIdx].status.isTerminal {
                runs[rIdx].status = .needsAttention
            }
        }
    }

    private func applyResolvedGateLocally(_ resolved: DecisionGateRecord) {
        for rIdx in runs.indices {
            guard let gIdx = runs[rIdx].gates.firstIndex(where: { $0.id == resolved.id }) else { continue }
            var existing = runs[rIdx].gates[gIdx]
            existing.status = resolved.status
            existing.selectedOption = resolved.selectedOption
            existing.reason = resolved.reason
            existing.decidedAtUnixMs = resolved.decidedAtUnixMs
            existing.actorDeviceId = resolved.actorDeviceId
            existing.decisionSignature = resolved.decisionSignature
            runs[rIdx].gates[gIdx] = existing
            if let nodeId = existing.nodeId, let nIdx = runs[rIdx].nodes.firstIndex(where: { $0.id == nodeId }) {
                switch resolved.status {
                case .approved: runs[rIdx].nodes[nIdx].status = .running
                case .rejected: runs[rIdx].nodes[nIdx].status = .failed
                case .expired: runs[rIdx].nodes[nIdx].status = .needsAttention
                case .pending: break
                }
            }
            let hasPending = runs[rIdx].gates.contains { $0.status == .pending }
            let hasProblemGate = runs[rIdx].gates.contains { $0.status == .rejected || $0.status == .expired }
            let hasProblemNode = runs[rIdx].nodes.contains { $0.status == .failed || $0.status == .needsAttention }
            if hasPending {
                runs[rIdx].status = .waitingGate
            } else if hasProblemGate || hasProblemNode {
                runs[rIdx].status = .needsAttention
            } else if resolved.status == .approved {
                runs[rIdx].status = .running
            }
        }
    }

    /// Clamps UTF-8 text to `maxBytes` cleanly on a Unicode scalar boundary (never splits multibyte scalars).
    static func clampUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        var out = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let cost = scalar.utf8.count
            if used + cost > maxBytes { break }
            out.append(scalar)
            used += cost
        }
        return String(out)
    }

    private static func describeSigningError(_ error: DecisionGateSigningError) -> String {
        switch error {
        case let .emptyField(field): return "签名载荷校验失败：\(field) 不能为空。"
        case let .whitespacePaddedField(field): return "签名载荷校验失败：\(field) 包含首尾空白。"
        case let .forbiddenControlCharacter(field): return "签名载荷校验失败：\(field) 包含非法控制字符或换行。"
        case let .negativeTimestamp(ts): return "签名载荷校验失败：非法负时间戳 \(ts)。"
        }
    }
}
