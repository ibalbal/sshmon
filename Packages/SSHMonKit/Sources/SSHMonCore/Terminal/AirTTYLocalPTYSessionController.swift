import Foundation
import Observation

/// Cross-platform `@MainActor @Observable` coordinator implementing §13.5 local PTY launch,
/// observe-then-one-shot-claim control handoff, attach-only retry, indeterminate reconciliation,
/// and strict `detach`/`close`/`forget` semantics over `TerminalSessionCore`.
@MainActor @Observable
public final class AirTTYLocalPTYSessionController: Identifiable {
    public nonisolated let id: UUID
    public let displayName: String

    public private(set) var core: TerminalSessionCore?
    public private(set) var isCreating = false
    public private(set) var isReconciling = false
    public private(set) var isCreationAbandoned = false
    public private(set) var createFailure: AirTTYLocalPTYLaunchError?
    public internal(set) var createdPTYSessionID: String?
    public private(set) var reconciledExit: AirTTYLocalPTYReconciledExit?
    public internal(set) var lastControlClaimError: String?
    public internal(set) var lastLifecycleNotice: AirTTYLocalPTYLifecycleNotice?
    /// True while a managed local PTY or uncontrolled local restore is completing its one-shot
    /// initial control claim so UI chrome does not flash a layout-shrinking observer banner.
    public internal(set) var isAwaitingInitialControlClaim = false

    @ObservationIgnored private let appearanceStore: TerminalAppearanceStore
    @ObservationIgnored private let checkpoints: TerminalCheckpointStore
    @ObservationIgnored let checkpointing: TerminalCheckpointContext?
    @ObservationIgnored private let hostingResolver: any TerminalHostingResolver
    @ObservationIgnored let connectionService: (any ConnectionService)?
    @ObservationIgnored private let launcher: (any AirTTYLocalPTYLaunching)?
    @ObservationIgnored private let initialSize: TerminalSize
    @ObservationIgnored private let requestContext: AirTTYConnectionRequestContext
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var launchGeneration: UInt64 = 0
    @ObservationIgnored private var lastRequest: AirTTYLocalPTYLaunchRequest?
    @ObservationIgnored var initialClaim = LogicalPTYInitialClaimState()
    @ObservationIgnored var initialClaimTask: Task<Void, Never>?
    @ObservationIgnored private var lastDeliveredQuotaHint: TerminalQuotaHint?

    @ObservationIgnored public var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored public var onOutputChunk: (@MainActor (String) -> Void)?
    @ObservationIgnored public var platformCallbacksProvider: (@MainActor () -> TerminalSessionPlatformCallbacks)?

    public init(
        id: UUID = UUID(),
        displayName: String,
        appearanceStore: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        hostingResolver: any TerminalHostingResolver,
        connectionService: (any ConnectionService)?,
        launcher: (any AirTTYLocalPTYLaunching)?,
        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        requestContext: AirTTYConnectionRequestContext = AirTTYConnectionRequestContext(source: .foreground)
    ) {
        self.id = id
        self.displayName = displayName
        self.appearanceStore = appearanceStore
        self.checkpoints = checkpoints
        self.checkpointing = checkpointing
        self.hostingResolver = hostingResolver
        self.connectionService = connectionService
        self.launcher = launcher
        self.initialSize = initialSize
        self.requestContext = requestContext
    }

    deinit { launchTask?.cancel(); initialClaimTask?.cancel() }

    // MARK: - Single-Source Read-Only Projections

    public var state: TerminalSessionState? { core?.state }
    public var currentAttachmentIdentity: TerminalAttachmentIdentity? { core?.currentAttachmentIdentity }
    public var hostedPTYSessionID: String? { core?.hostedPTYSessionID ?? createdPTYSessionID ?? reconciledExit?.ptySessionID }
    public var isRequestingControl: Bool { core?.isRequestingControl == true }
    public var isHistoryOnly: Bool { core?.state.isHistoryOnly == true }
    public var isAttached: Bool { if case .attached = core?.state.link { return true }; return false }

    public var isConnecting: Bool {
        if isCreating || isReconciling { return true }
        if case .connecting = core?.state.link { return true }
        return false
    }

    public var isRunning: Bool {
        guard let state = core?.state, !state.isHistoryOnly else { return false }
        switch state.link {
        case .attached, .reconnecting, .daemonRestarting: return true
        case .restored, .connecting, .ended: return false
        }
    }

    public var isObserverReadOnly: Bool {
        guard let state = core?.state, !state.isHistoryOnly, case .attached = state.link else { return false }
        return state.controlState?.role == .observer && !state.canWrite
    }

    public var exitCode: Int32? {
        if case .ended(let code, _) = core?.state.link { return code }
        return reconciledExit?.exitCode
    }

    public var linkError: AirTTYConnError? {
        if case .ended(_, let error) = core?.state.link { return error }
        return nil
    }

    public var canRetryAttachOnly: Bool {
        guard createdPTYSessionID != nil, reconciledExit == nil, !isCreating, !isReconciling else { return false }
        if case .ended(_, let error) = core?.state.link { return error != nil }
        return core == nil
    }

    // MARK: - Launch, Restore, Retry & Reconcile

    public func start(request: AirTTYLocalPTYLaunchRequest) {
        guard createFailure?.isIndeterminate != true else { return }
        guard let (generation, launcher) = prepareLaunch(request: request) else { return }
        launchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performManagedCreate(request: request, launcher: launcher, generation: generation)
        }
    }

    /// Restarts an ended hosted PTY preserving the exact `request.sessionID` (pane/hook single owner).
    /// Clears any already-exited tombstone for `request.sessionID` in `netd`'s 5-minute TTL table first
    /// without ever terminating a still-running session. Refuses to create while creation is `.indeterminate`.
    public func restart(request: AirTTYLocalPTYLaunchRequest) {
        guard createFailure?.isIndeterminate != true else { return }
        guard let (generation, launcher) = prepareLaunch(request: request) else { return }
        launchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let connectionService = self.connectionService {
                    let sessions = try await connectionService.ptySessions.list(peerNodeID: nil)
                    guard self.launchGeneration == generation, !Task.isCancelled else { return }
                    let expectedID = request.sessionID.uuidString
                    if let exited = sessions.first(where: { $0.ptySessionID == expectedID && $0.exited }) {
                        do {
                            try await connectionService.ptySessions.terminate(
                                ptySessionID: exited.ptySessionID,
                                peerNodeID: nil
                            )
                        } catch let connError as AirTTYConnError where connError.code == .sessionNotFound {
                            // Exited tombstone already expired before terminate; safe to proceed with create.
                        }
                    }
                }
                guard self.launchGeneration == generation, !Task.isCancelled else { return }
                await self.performManagedCreate(request: request, launcher: launcher, generation: generation)
            } catch is CancellationError {
                guard self.launchGeneration == generation else { return }
                self.isCreating = false; self.isAwaitingInitialControlClaim = false; self.onStateChanged?()
            } catch {
                guard self.launchGeneration == generation else { return }
                self.isCreating = false; self.isAwaitingInitialControlClaim = false
                self.createFailure = Self.mapLaunchError(error, defaultInvalid: false); self.onStateChanged?()
            }
        }
    }

    private func prepareLaunch(
        request: AirTTYLocalPTYLaunchRequest
    ) -> (UInt64, any AirTTYLocalPTYLaunching)? {
        cancelInFlightLaunch()
        let generation = launchGeneration
        isCreationAbandoned = false
        createFailure = nil
        createdPTYSessionID = nil
        reconciledExit = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        initialClaim = LogicalPTYInitialClaimState(ptySessionID: nil, phase: .consumed)
        lastRequest = request

        do { try request.validate() } catch {
            createFailure = Self.mapLaunchError(error, defaultInvalid: true); onStateChanged?(); return nil
        }
        guard request.requiresManagedCreate else {
            attachViaConnectionService(
                intent: .new, term: request.term, labels: request.labels, size: request.size
            )
            return nil
        }
        guard let launcher else {
            createFailure = .policyDenied(message: "当前环境未配置本地宿主终端启动器。"); onStateChanged?(); return nil
        }
        initialClaim = LogicalPTYInitialClaimState(ptySessionID: nil, phase: .armed(.creator))
        isCreating = true; isAwaitingInitialControlClaim = true; onStateChanged?()
        return (generation, launcher)
    }

    private func performManagedCreate(
        request: AirTTYLocalPTYLaunchRequest,
        launcher: any AirTTYLocalPTYLaunching,
        generation: UInt64
    ) async {
        do {
            let result = try await launcher.createLocalPTY(request)
            guard launchGeneration == generation, !Task.isCancelled else { return }
            isCreating = false
            createdPTYSessionID = result.ptySessionID
            if case .armed(let mode) = initialClaim.phase {
                initialClaim = LogicalPTYInitialClaimState(ptySessionID: result.ptySessionID, phase: .armed(mode))
            } else {
                initialClaim = LogicalPTYInitialClaimState(ptySessionID: result.ptySessionID, phase: .consumed)
            }
            attachToHostedPTY(
                ptySessionID: result.ptySessionID, resumeOffset: 0,
                term: request.term, labels: request.labels, size: request.size
            )
        } catch is CancellationError {
            guard launchGeneration == generation else { return }
            isCreating = false; isAwaitingInitialControlClaim = false; onStateChanged?()
        } catch {
            guard launchGeneration == generation else { return }
            isCreating = false; isAwaitingInitialControlClaim = false
            createFailure = Self.mapLaunchError(error, defaultInvalid: false); onStateChanged?()
        }
    }

    /// Reattaches to an already-created hosted PTY through `AirTTYPTYControlState.resume`.
    /// Defaults to `.never` (observe-only); pass `.ifUncontrolled` to auto-claim once when uncontrolled.
    /// Strict one-shot eligibility is owned per logical PTY: reattaching the same `ptySessionID`
    /// after it has already evaluated or forbidden its initial claim never re-claims.
    public func attachExisting(
        ptySessionID: String,
        resumeOffset: UInt64 = 0,
        labels: [String: String] = [:],
        term: String = "xterm-256color",
        size: TerminalSize? = nil,
        checkpointRead: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        initialControlClaim: InitialControlClaimPolicy = .never
    ) {
        let nextClaim = initialClaim.nextForAttachExisting(
            ptySessionID: ptySessionID,
            currentPTYSessionID: createdPTYSessionID,
            alreadyObservedControlState: core.map { initialClaim.isBound(to: $0) && $0.hasObservedDeliveredControlState } == true,
            restorationMode: restorationMode,
            policy: initialControlClaim
        )
        cancelInFlightLaunch()
        isCreationAbandoned = false
        createFailure = nil
        reconciledExit = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        createdPTYSessionID = ptySessionID
        lastRequest = nil
        initialClaim = nextClaim
        attachToHostedPTY(
            ptySessionID: ptySessionID, resumeOffset: resumeOffset,
            term: term, labels: labels, size: size ?? initialSize,
            checkpointRead: checkpointRead, restorationMode: restorationMode
        )
    }

    /// Starts a custom transport (e.g. Demo preview transport) through the same `TerminalSessionCore` pipeline.
    public func startCustomTransport(
        _ transport: any TerminalPTYTransport,
        hostingResolver customResolver: (any TerminalHostingResolver)? = nil,
        size: TerminalSize? = nil
    ) {
        cancelInFlightLaunch()
        isCreationAbandoned = false
        createFailure = nil
        createdPTYSessionID = nil
        reconciledExit = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        initialClaim = LogicalPTYInitialClaimState(ptySessionID: nil, phase: .consumed)
        installAndStartCore(
            transport: transport, intent: .new,
            hostingResolver: customResolver ?? hostingResolver,
            checkpointRead: nil, restorationMode: .automatic, size: size ?? initialSize
        )
    }

    /// Retries attaching to an already-created `ptySessionID` without re-sending `POST /v1/agent/local-pty`.
    /// Inherits the logical PTY's single-owner `initialClaim` state directly (never re-derives from `lastRequest`).
    public func retryAttach() {
        guard let ptyID = createdPTYSessionID, reconciledExit == nil, !isCreating, !isReconciling else { return }
        clearTransientInitialClaimWait()
        createFailure = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        if initialClaim.ptySessionID != ptyID
            || core.map({ initialClaim.isBound(to: $0) && $0.hasObservedDeliveredControlState }) == true {
            initialClaim = LogicalPTYInitialClaimState(ptySessionID: ptyID, phase: .consumed)
        }
        attachToHostedPTY(
            ptySessionID: ptyID, resumeOffset: 0,
            term: lastRequest?.term ?? "xterm-256color",
            labels: lastRequest?.labels ?? [:],
            size: lastRequest?.size ?? initialSize
        )
    }

    /// Reconciles an `.indeterminate` POST failure against `ConnectionService.ptySessions.list(peerNodeID: nil)`.
    /// Attaches when alive, or reports the true exited outcome (never missing/retryable) when already exited.
    @discardableResult
    public func reconcileIndeterminateCreation() async -> Bool {
        guard case .indeterminate = createFailure,
              let request = lastRequest, let connectionService, !isReconciling else { return false }

        let generation = launchGeneration
        lastLifecycleNotice = nil
        isReconciling = true
        onStateChanged?()
        do {
            let sessions = try await connectionService.ptySessions.list(peerNodeID: nil)
            guard launchGeneration == generation else { return false }
            isReconciling = false
            let expectedID = request.sessionID.uuidString
            if let existing = sessions.first(where: { $0.ptySessionID == expectedID }) {
                createFailure = nil
                lastLifecycleNotice = nil
                if existing.exited {
                    createdPTYSessionID = nil
                    lastRequest = nil
                    initialClaim = LogicalPTYInitialClaimState(ptySessionID: nil, phase: .consumed)
                    reconciledExit = AirTTYLocalPTYReconciledExit(
                        ptySessionID: existing.ptySessionID,
                        exitCode: existing.exitCode
                    )
                    onStateChanged?()
                    return true
                }
                reconciledExit = nil
                createdPTYSessionID = existing.ptySessionID
                if existing.opener.kind == .share { lastRequest = nil }
                initialClaim = initialClaim.reconciled(
                    livePTYSessionID: existing.ptySessionID,
                    isShare: existing.opener.kind == .share
                )
                attachToHostedPTY(
                    ptySessionID: existing.ptySessionID, resumeOffset: 0,
                    term: request.term, labels: request.labels, size: request.size
                )
                return true
            }
            // 05C-B leftover #1: absence from list does NOT clear `.indeterminate`.
            // Only a confirmed host outcome or explicit `abandonIndeterminateCreation()` exits `.indeterminate`.
            createFailure = .indeterminate(message: "后台会话列表中暂未找到该会话，请继续检查后台会话或显式放弃创建。")
            onStateChanged?()
            return false
        } catch {
            guard launchGeneration == generation else { return false }
            isReconciling = false
            createFailure = .indeterminate(message: "检查后台会话列表失败：\(error.localizedDescription)")
            onStateChanged?()
            return false
        }
    }

    /// Explicitly abandons an `.indeterminate` creation so the user can close the tab or start fresh.
    public func abandonIndeterminateCreation() {
        guard case .indeterminate = createFailure else { return }
        cancelInFlightLaunch()
        createFailure = nil
        createdPTYSessionID = nil
        lastRequest = nil
        initialClaim = LogicalPTYInitialClaimState(ptySessionID: nil, phase: .consumed)
        lastLifecycleNotice = nil
        isCreationAbandoned = true
        onStateChanged?()
    }

    public func waitForLaunchSettlement() async { await launchTask?.value }

    // MARK: - Private Core Wiring & Observation

    private static func mapLaunchError(_ error: any Error, defaultInvalid: Bool) -> AirTTYLocalPTYLaunchError {
        if let launchError = error as? AirTTYLocalPTYLaunchError { return launchError }
        if let connError = error as? AirTTYConnError {
            return connError.code == .upgradeRequired
                ? .upgradeRequired(connError) : .daemonUnavailable(message: connError.message)
        }
        return defaultInvalid
            ? .invalidRequest(message: error.localizedDescription)
            : .daemonUnavailable(message: error.localizedDescription)
    }

    func cancelInFlightLaunch() {
        launchGeneration &+= 1
        launchTask?.cancel(); launchTask = nil
        initialClaimTask?.cancel(); initialClaimTask = nil
        isCreating = false; isReconciling = false
        isAwaitingInitialControlClaim = false
    }

    private func attachToHostedPTY(
        ptySessionID: String, resumeOffset: UInt64,
        term: String, labels: [String: String], size: TerminalSize,
        checkpointRead: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic
    ) {
        let confirmed: AirTTYConfirmedControl? = core?.hostedPTYSessionID == ptySessionID
            ? AirTTYConfirmedControl(delivered: core?.state.controlState, latest: core?.state.controlState) : nil
        let decision = AirTTYPTYControlState.resume(
            ptySessionID: ptySessionID, resumeOffset: resumeOffset,
            archive: checkpointRead?.checkpoint, confirmed: confirmed)
        attachViaConnectionService(
            intent: .restore(decision.resume), term: term, labels: labels, size: size,
            checkpointRead: decision.screen == nil ? nil : checkpointRead, restorationMode: restorationMode)
    }

    private func attachViaConnectionService(
        intent: AirTTYTerminalOpenIntent, term: String, labels: [String: String], size: TerminalSize,
        checkpointRead: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic
    ) {
        guard let connectionService else {
            initialClaim = LogicalPTYInitialClaimState(ptySessionID: createdPTYSessionID, phase: .consumed)
            isAwaitingInitialControlClaim = false
            createFailure = .daemonUnavailable(message: "本地连接服务尚未就绪。")
            onStateChanged?()
            return
        }
        let target = AirTTYConnectionTarget(serverID: "local", local: true, host: "", port: 0, username: "")
        let attachment = AirTTYTerminalAttachment(
            service: connectionService, target: target,
            size: size, term: term, name: displayName, labels: labels,
            credentialSource: nil, requestContext: requestContext
        )
        isAwaitingInitialControlClaim = (initialClaim.isEligibleOnNextAttach && restorationMode != .deferredAttach)
        installAndStartCore(
            transport: attachment, intent: intent, hostingResolver: hostingResolver,
            checkpointRead: checkpointRead, restorationMode: restorationMode, size: size
        )
    }

    private func installAndStartCore(
        transport: any TerminalPTYTransport, intent: AirTTYTerminalOpenIntent,
        hostingResolver: any TerminalHostingResolver,
        checkpointRead: AirTTYCheckpointRead?, restorationMode: TerminalRestorationMode, size: TerminalSize
    ) {
        if let previousCore = core {
            Task { @MainActor in await previousCore.detach() }
        }
        lastDeliveredQuotaHint = nil
        let callbacks = platformCallbacksProvider?() ?? TerminalSessionPlatformCallbacks()
        let nextCore = TerminalSessionCore(
            id: id, transport: transport, appearance: appearanceStore,
            checkpoints: checkpoints, checkpointing: checkpointing,
            hostingResolver: hostingResolver, restoring: checkpointRead,
            restorationMode: restorationMode, opening: intent,
            initialSize: size, provenance: .local, platformCallbacks: callbacks
        )
        core = nextCore
        initialClaim.boundCoreID = ObjectIdentifier(nextCore)
        observeCore(nextCore)
        nextCore.start()
        onStateChanged?()
    }

    private func observeCore(_ observedCore: TerminalSessionCore) {
        withObservationTracking {
            _ = observedCore.state
            _ = observedCore.isRequestingControl
            _ = observedCore.lastReconnectFailure
            _ = observedCore.hostedPTYSessionID
        } onChange: { [weak self, weak observedCore] in
            Task { @MainActor [weak self, weak observedCore] in
                guard let self, let observedCore, self.core === observedCore else { return }
                self.observeCore(observedCore)
                self.handleObservedCoreUpdate(observedCore)
            }
        }
    }

    func handleObservedCoreUpdate(_ observedCore: TerminalSessionCore) {
        reconcileInitialControlClaim(for: observedCore)
        if let hint = observedCore.state.quotaHint {
            if hint != lastDeliveredQuotaHint {
                lastDeliveredQuotaHint = hint
                forwardQuotaHintIfNeeded(hint, from: observedCore)
            }
        } else {
            lastDeliveredQuotaHint = nil
        }
        onStateChanged?()
    }

    private func forwardQuotaHintIfNeeded(_ hint: TerminalQuotaHint, from observedCore: TerminalSessionCore) {
        guard onOutputChunk != nil else { return }
        let startRow = max(0, observedCore.state.scroll.bottomLine)
        let range = TerminalTextRange(startRow: startRow, startCol: 0, endRow: Int.max, endCol: Int.max)
        Task { @MainActor [weak self, weak observedCore] in
            guard let self, let observedCore, self.core === observedCore,
                  observedCore.state.quotaHint != nil,
                  let onOutputChunk = self.onOutputChunk else { return }
            let screen = await observedCore.screenText(range: range)
            guard self.core === observedCore, observedCore.state.quotaHint != nil else { return }
            let payload = screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? hint.text : screen
            onOutputChunk(payload)
        }
    }
}
