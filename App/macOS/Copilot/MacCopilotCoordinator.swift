import AppKit
import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac
import SSHMonShared

/// Coordinates macOS Soul Copilot (`v3` / `<|airtty:v1|>`) state, preferences, runtime inventory, and L1 memory.
@MainActor
@Observable
final class MacCopilotCoordinator {
    enum BarMode: String, CaseIterable, Identifiable, Sendable {
        case commandAndAction
        case explain
        case translate
        case summarize

        var id: String { rawValue }

        var title: String {
            switch self {
            case .commandAndAction: return "命令 / 动作"
            case .explain: return "排障诊断"
            case .translate: return "输出翻译"
            case .summarize: return "长输出摘要"
            }
        }

        var placeholder: String {
            switch self {
            case .commandAndAction:
                return "输入自然语言生成当前主机命令或执行软件动作（如：查看占用 8080 端口的进程 / 向右分屏）…"
            case .explain:
                return "留空自动诊断最近一条报错命令，或粘贴报错片段…"
            case .translate:
                return "留空自动翻译最近终端/AI 输出（完整保留代码块与路径），或输入文本…"
            case .summarize:
                return "留空自动提炼最近长输出关键结论，或粘贴日志文本…"
            }
        }
    }

    enum BarResult: Equatable, Sendable {
        case shellCommand(command: String, risk: AirTTYCopilotRiskAssessment, target: MacCopilotBoundTarget?, latencyMs: Double)
        case appAction(call: AirTTYCopilotActionCall, summary: String, target: MacCopilotBoundTarget?, latencyMs: Double)
        case explanation(explanation: AirTTYCopilotExplanation, risk: AirTTYCopilotRiskAssessment?, target: MacCopilotBoundTarget?, latencyMs: Double)
        case textOutput(title: String, body: String, latencyMs: Double)

        var boundTarget: MacCopilotBoundTarget? {
            switch self {
            case .shellCommand(_, _, let target, _),
                 .appAction(_, _, let target, _),
                 .explanation(_, _, let target, _):
                return target
            case .textOutput:
                return nil
            }
        }
    }

    struct SelfCheckReport: Equatable, Sendable {
        let passed: Bool
        let headline: String
        let detail: String
    }

    enum BarInputSource: Equatable, Sendable {
        case barDraft
        case liveTerminalOnly
    }

    let dataRoot: AirTTYDataRoot
    let isDemo: Bool
    let sandboxPolicy: AirTTYCopilotSandboxPolicy
    let memoryStore: AirTTYCopilotMemoryStore
    let inferenceService: any AirTTYCopilotInferencing

    var preferences: MacCopilotPreferences
    var inventory: AirTTYCopilotRuntimeInventory
    var tierStates: [AirTTYCopilotModelTier: AirTTYCopilotTierState] = [:]
    var canvasCueByPane: [TerminalPaneID: AirTTYCopilotCanvasCue] = [:]

    var barMode: BarMode = .commandAndAction
    var translateDirection: String = "en2zh"
    var barDraft: String = ""
    var isBarBusy: Bool = false
    var barResult: BarResult?
    var barErrorMessage: String?

    var isRunningSelfCheck: Bool = false
    var selfCheckReport: SelfCheckReport?
    var memoryEntryCount: Int = 0
    var hasClearableMemory: Bool = false
    var memoryPersistenceError: String?

    @ObservationIgnored var perceptionTasksByPane: [TerminalPaneID: Task<Void, Never>] = [:]
    @ObservationIgnored var diagnosisTasksByPane: [TerminalPaneID: Task<Void, Never>] = [:]
    @ObservationIgnored var completionIngestionTailByPane: [TerminalPaneID: Task<Void, Never>] = [:]
    @ObservationIgnored var completionIngestionTokensByPane: [TerminalPaneID: UInt64] = [:]
    @ObservationIgnored private(set) var memoryIngestionEpoch: UInt64 = 0
    @ObservationIgnored private(set) var minimumAcceptedCompletionSequence: UInt64
    @ObservationIgnored var outputReconcileTasksByPane: [TerminalPaneID: Task<Void, Never>] = [:]
    @ObservationIgnored var canvasDeliveryTasksByPane: [TerminalPaneID: Task<Void, Never>] = [:]
    @ObservationIgnored var barTask: Task<Void, Never>?
    @ObservationIgnored var deliveryTask: Task<Void, Never>?

    init(
        dataRoot: AirTTYDataRoot,
        isDemo: Bool,
        sandboxPolicy: AirTTYCopilotSandboxPolicy = MacCopilotBuildTrack.sandboxPolicy,
        inferenceService: (any AirTTYCopilotInferencing)? = nil
    ) {
        self.dataRoot = dataRoot
        self.isDemo = isDemo
        self.sandboxPolicy = sandboxPolicy
        let loadedPrefs = MacCopilotPreferences.load(from: dataRoot.defaults, isDemo: isDemo)
        self.preferences = loadedPrefs
        self.minimumAcceptedCompletionSequence = loadedPrefs.isEnabled ? 0 : .max
        let memStore = AirTTYCopilotMemoryStore(persistenceDirectory: isDemo ? nil : dataRoot.persistenceDirectory)
        self.memoryStore = memStore
        self.memoryEntryCount = memStore.totalEntryCount
        self.hasClearableMemory = memStore.hasClearableContent
        self.memoryPersistenceError = memStore.lastPersistenceError
        self.inventory = AirTTYCopilotModelLocator.discover(
            dataRoot: dataRoot,
            sandboxPolicy: sandboxPolicy,
            customModelDirectory: loadedPrefs.customModelDirectory,
            customServerPath: loadedPrefs.customServerPath
        )
        if let inferenceService {
            self.inferenceService = inferenceService
        } else if isDemo {
            self.inferenceService = FakeAirTTYCopilotInferenceService(availability: .ready)
        } else {
            self.inferenceService = AirTTYLocalLlamaServerService(
                dataRoot: dataRoot,
                sandboxPolicy: sandboxPolicy,
                customModelDirectory: loadedPrefs.customModelDirectory,
                customServerPath: loadedPrefs.customServerPath
            )
        }
    }

    func updatePreferences(_ mutate: (inout MacCopilotPreferences) -> Void) {
        var next = preferences
        mutate(&next)
        guard next != preferences else { return }
        let wasEnabled = preferences.isEnabled
        let pathsChanged = (next.customModelDirectory != preferences.customModelDirectory)
            || (next.customServerPath != preferences.customServerPath)
        preferences = next
        next.save(to: dataRoot.defaults, isDemo: isDemo)
        if !next.isEnabled {
            cancelAllCompletionIngestion(fenceOverride: .max)
            clearBarOutput()
            clearAllCanvasCues()
            memoryStore.clearEphemeralSessionContext()
            syncMemoryMetrics()
        } else if !wasEnabled {
            minimumAcceptedCompletionSequence = TerminalCompletionSequence.captureFence()
        }
        if pathsChanged {
            Task { @MainActor in
                await inferenceService.updateConfiguration(
                    customModelDirectory: next.customModelDirectory,
                    customServerPath: next.customServerPath
                )
                await refreshRuntimeStatus()
            }
        }
    }

    func refreshRuntimeStatus() async {
        inventory = await inferenceService.inventory()
        tierStates = await inferenceService.tierStates()
        syncMemoryMetrics()
    }

    func syncMemoryMetrics() {
        memoryEntryCount = memoryStore.totalEntryCount
        hasClearableMemory = memoryStore.hasClearableContent
        memoryPersistenceError = memoryStore.lastPersistenceError
    }

    func clearMemory() {
        cancelAllCompletionIngestion()
        do {
            try memoryStore.clearAll()
            syncMemoryMetrics()
        } catch {
            syncMemoryMetrics()
            memoryPersistenceError = "清空本地记忆文件失败：\(error.localizedDescription)"
        }
    }

    func cancelAllCompletionIngestion(fenceOverride: UInt64? = nil) {
        memoryIngestionEpoch &+= 1
        minimumAcceptedCompletionSequence = fenceOverride
            ?? (preferences.isEnabled ? TerminalCompletionSequence.captureFence() : .max)
        for (_, task) in completionIngestionTailByPane {
            task.cancel()
        }
        completionIngestionTailByPane.removeAll()
    }

    /// Single unified full-command PTY delivery owner shared by floating-bar execution/insertion and canvas error-fix insertion.
    /// Stages pending lossless provenance before `core.deliver` when `liveScreen.isProvenEmptyShellPrompt` holds an active
    /// OSC 133 `133;B` `liveCommandInputBlockID`, and rolls back pending state on any non-`.written` outcome or cancellation.
    func deliverVerifiedFullCommand(
        _ singleLine: String,
        appendCarriageReturn: Bool,
        hostScope: String,
        liveScreen: TerminalActiveScreenSnapshot,
        core: TerminalSessionCore,
        writeTarget: TerminalWriteTarget
    ) async -> Bool {
        guard !Task.isCancelled, preferences.isEnabled else { return false }
        let stagedBlockID: UInt64?
        if liveScreen.isProvenEmptyShellPrompt,
           let editBlockID = liveScreen.liveCommandInputBlockID,
           editBlockID != 0 {
            memoryStore.stagePendingLosslessCommand(
                hostScope: hostScope,
                sessionID: core.instanceID,
                blockID: editBlockID,
                expectedEditGeneration: liveScreen.ptyEditMutationGeneration &+ 1,
                command: singleLine
            )
            stagedBlockID = editBlockID
        } else {
            stagedBlockID = nil
        }
        let payload = appendCarriageReturn ? "\(singleLine)\r" : singleLine
        let outcome = await core.deliver(.text(payload), to: writeTarget)
        guard !Task.isCancelled, preferences.isEnabled, case .written = outcome else {
            if let stagedBlockID {
                memoryStore.discardPendingLosslessCommand(
                    hostScope: hostScope, sessionID: core.instanceID, blockID: stagedBlockID
                )
            }
            return false
        }
        return true
    }

    func clearBarOutput() {
        barTask?.cancel()
        barTask = nil
        deliveryTask?.cancel()
        deliveryTask = nil
        isBarBusy = false
        barResult = nil
        barErrorMessage = nil
    }

    func clearAllCanvasCues() {
        for (_, t) in perceptionTasksByPane { t.cancel() }
        perceptionTasksByPane.removeAll()
        for (_, t) in diagnosisTasksByPane { t.cancel() }
        diagnosisTasksByPane.removeAll()
        for (_, t) in outputReconcileTasksByPane { t.cancel() }
        outputReconcileTasksByPane.removeAll()
        for (_, t) in canvasDeliveryTasksByPane { t.cancel() }
        canvasDeliveryTasksByPane.removeAll()
        canvasCueByPane.removeAll()
    }

    func shutdown() async {
        cancelAllCompletionIngestion(fenceOverride: .max)
        clearBarOutput()
        clearAllCanvasCues()
        await inferenceService.shutdownAll()
    }
}
