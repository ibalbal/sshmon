import Foundation

/// Public policy governing one-shot initial write-control claiming when attaching to an existing local hosted PTY.
/// Unconditional `.creator` eligibility is restricted to the internal managed-create lifecycle.
public enum InitialControlClaimPolicy: Equatable, Sendable {
    /// Never auto-claim (shared visitor sessions, explicit observe-only).
    case never
    /// Claim once on first attach ONLY when no other controller holds the PTY (`!controlState.hasActiveController`).
    case ifUncontrolled
}

enum InitialControlClaimMode: Equatable, Sendable {
    case never
    case creator
    case ifUncontrolled

    init(_ policy: InitialControlClaimPolicy) {
        switch policy {
        case .never: self = .never
        case .ifUncontrolled: self = .ifUncontrolled
        }
    }
}

/// Single-owner lifecycle state for one-shot initial write-control eligibility per logical hosted PTY.
struct LogicalPTYInitialClaimState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// Deferred attach (`viewHistory` / background cold-restore tab) awaiting first live attach.
        case deferred(InitialControlClaimMode)
        /// Armed for the first live attach that delivers control state; preserved across attach retries.
        case armed(InitialControlClaimMode)
        /// Permanently evaluated or explicitly forbidden (`.never`, `.share`, history-only).
        case consumed
    }

    var ptySessionID: String?
    /// Identity of the installed `TerminalSessionCore` currently owning this logical PTY lifecycle.
    /// `nil` while a new managed create is in flight so a late callback from the previous Core cannot
    /// consume or clear the new launch's `.armed(.creator)` eligibility.
    var boundCoreID: ObjectIdentifier?
    var phase: Phase = .consumed

    func isBound(to core: TerminalSessionCore) -> Bool {
        boundCoreID == ObjectIdentifier(core)
    }

    var armedMode: InitialControlClaimMode {
        if case .armed(let mode) = phase { return mode }
        return .never
    }

    var isEligibleOnNextAttach: Bool { armedMode != .never }

    func nextForAttachExisting(
        ptySessionID: String,
        currentPTYSessionID: String?,
        alreadyObservedControlState: Bool = false,
        restorationMode: TerminalRestorationMode,
        policy: InitialControlClaimPolicy
    ) -> LogicalPTYInitialClaimState {
        let isSameLogicalPTY = !ptySessionID.isEmpty && currentPTYSessionID == ptySessionID
        let effectivelyConsumed = isSameLogicalPTY && (phase == .consumed || alreadyObservedControlState)
        let requested = InitialControlClaimMode(policy)
        if restorationMode == .historyOnly || ptySessionID.isEmpty {
            return LogicalPTYInitialClaimState(ptySessionID: ptySessionID.isEmpty ? nil : ptySessionID, phase: .consumed)
        }
        if restorationMode == .deferredAttach {
            if effectivelyConsumed {
                return LogicalPTYInitialClaimState(ptySessionID: ptySessionID, phase: .consumed)
            }
            return LogicalPTYInitialClaimState(ptySessionID: ptySessionID, phase: .deferred(requested))
        }
        if effectivelyConsumed {
            return LogicalPTYInitialClaimState(ptySessionID: ptySessionID, phase: .consumed)
        }
        return LogicalPTYInitialClaimState(
            ptySessionID: ptySessionID,
            phase: requested == .never ? .consumed : .armed(requested)
        )
    }

    func reconciled(livePTYSessionID: String, isShare: Bool) -> LogicalPTYInitialClaimState {
        guard !isShare, case .armed(let mode) = phase else {
            return LogicalPTYInitialClaimState(ptySessionID: livePTYSessionID, phase: .consumed)
        }
        return LogicalPTYInitialClaimState(ptySessionID: livePTYSessionID, phase: .armed(mode))
    }
}

/// Control arbitration, reconnect, checkpoint persistence, and strict §13.8.2
/// `detach`/`close`/`forget` lifecycle for `AirTTYLocalPTYSessionController`.
@MainActor
extension AirTTYLocalPTYSessionController {
    @discardableResult
    public func attachIfDeferred(
        initialControlClaim: InitialControlClaimPolicy? = nil
    ) async -> AirTTYTerminalStartResult {
        guard let targetCore = core, targetCore.isAwaitingDeferredAttach else { return .revoked }
        switch initialClaim.phase {
        case .deferred(let deferredMode):
            let chosen = initialControlClaim.map(InitialControlClaimMode.init) ?? deferredMode
            if chosen != .never, createdPTYSessionID?.isEmpty == false {
                initialClaim.phase = .armed(chosen)
                isAwaitingInitialControlClaim = true
            } else {
                initialClaim.phase = .consumed
                isAwaitingInitialControlClaim = false
            }
        case .armed(let armedMode):
            if initialControlClaim == .never {
                initialClaim.phase = .consumed
                isAwaitingInitialControlClaim = false
            } else {
                isAwaitingInitialControlClaim = (armedMode != .never)
            }
        case .consumed:
            isAwaitingInitialControlClaim = false
        }
        onStateChanged?()
        let result = await targetCore.attachIfDeferred()
        if result == .revoked, core === targetCore {
            clearTransientInitialClaimWait()
            onStateChanged?()
        }
        return result
    }

    func reconcileInitialControlClaim(for observedCore: TerminalSessionCore) {
        guard initialClaim.isBound(to: observedCore) else { return }
        if case .armed(let mode) = initialClaim.phase, mode != .never,
           case .attached(let info) = observedCore.state.link,
           let controlState = observedCore.state.controlState {
            initialClaim.phase = .consumed
            let arbitration = observedCore.deliveredArbitrationSnapshot
            let blockedByPolicy: Bool = switch mode {
            case .never: true
            case .creator: false
            case .ifUncontrolled:
                controlState.hasActiveController
                    || arbitration.hasActiveController
                    || arbitration.otherControllerObservedSeq > 0
            }
            if info.replacedSession
                || info.accessScope == .guest
                || observedCore.state.shellReplacedNotice
                || controlState.role == .controller
                || blockedByPolicy {
                clearTransientInitialClaimWait()
            } else if let expectedPTY = createdPTYSessionID, !expectedPTY.isEmpty {
                let requireUncontrolled = (mode == .ifUncontrolled)
                let ptySessions = requireUncontrolled ? connectionService?.ptySessions : nil
                initialClaimTask?.cancel()
                initialClaimTask = Task { @MainActor [weak self, weak observedCore] in
                    guard let observedCore else { return }
                    if requireUncontrolled {
                        let verified = await Self.confirmAuthoritativeUncontrolledLocalOwnerPTY(
                            ptySessions: ptySessions,
                            expectedPTYSessionID: expectedPTY
                        )
                        guard let self, self.core === observedCore, !Task.isCancelled else { return }
                        let postCheck = observedCore.deliveredArbitrationSnapshot
                        let controllerSeen = observedCore.state.controlState?.hasActiveController == true
                            || postCheck.hasActiveController
                            || postCheck.otherControllerObservedSeq > 0
                        guard verified && !controllerSeen else {
                            self.clearTransientInitialClaimWait()
                            self.lastControlClaimError = nil
                            self.onStateChanged?()
                            return
                        }
                    }
                    let result = await observedCore.claimInitialControlOnce(
                        expectedPTYSessionID: expectedPTY,
                        requireUncontrolled: requireUncontrolled
                    )
                    guard let self, self.core === observedCore, !Task.isCancelled else { return }
                    self.initialClaimTask = nil
                    switch result {
                    case .alreadyController:
                        self.isAwaitingInitialControlClaim = false
                        self.handleControlClaimResult(result)
                    case .submitted:
                        self.settleInitialControlClaimIfFinished(for: observedCore)
                        self.handleControlClaimResult(result)
                    case .unavailable, .superseded:
                        self.isAwaitingInitialControlClaim = false
                        if requireUncontrolled {
                            self.lastControlClaimError = nil
                            self.onStateChanged?()
                        } else {
                            self.handleControlClaimResult(result)
                        }
                    case .failed:
                        self.isAwaitingInitialControlClaim = false
                        self.handleControlClaimResult(result)
                    }
                }
            } else {
                clearTransientInitialClaimWait()
            }
            return
        }
        settleInitialControlClaimIfFinished(for: observedCore)
    }

    private nonisolated static func confirmAuthoritativeUncontrolledLocalOwnerPTY(
        ptySessions: (any PTYSessionService)?,
        expectedPTYSessionID: String
    ) async -> Bool {
        guard let ptySessions else { return false }
        do {
            let sessions = try await ptySessions.list(peerNodeID: nil)
            guard let live = sessions.first(where: { $0.ptySessionID == expectedPTYSessionID && !$0.exited }) else {
                return false
            }
            guard live.opener.kind != .share else { return false }
            return !live.attachments.contains(where: \.isController)
        } catch {
            return false
        }
    }

    /// Clears only transient in-flight UI/task wait state; does NOT alter `initialClaim.phase`
    /// so an unconsumed `.armed(mode)` survives a pre-attach failure into `retryAttach()`.
    func clearTransientInitialClaimWait() {
        initialClaimTask?.cancel()
        initialClaimTask = nil
        isAwaitingInitialControlClaim = false
    }

    func settleInitialControlClaimIfFinished(for observedCore: TerminalSessionCore) {
        guard initialClaim.isBound(to: observedCore) else { return }
        switch observedCore.state.link {
        case .ended, .reconnecting, .daemonRestarting:
            if observedCore.hasObservedDeliveredControlState, case .armed = initialClaim.phase {
                initialClaim.phase = .consumed
            }
            if isAwaitingInitialControlClaim { clearTransientInitialClaimWait() }
            return
        default:
            break
        }
        guard isAwaitingInitialControlClaim else { return }
        if observedCore.state.canWrite || observedCore.state.controlState?.role == .controller {
            clearTransientInitialClaimWait()
            return
        }
        switch observedCore.state.link {
        case .attached(let info):
            if info.replacedSession || info.accessScope == .guest || observedCore.state.shellReplacedNotice {
                clearTransientInitialClaimWait()
                return
            }
            if initialClaimTask == nil, !initialClaim.isEligibleOnNextAttach, !observedCore.isRequestingControl {
                clearTransientInitialClaimWait()
            }
        case .ended, .reconnecting, .daemonRestarting, .connecting, .restored:
            break
        }
    }

    @discardableResult
    public func requestControl() async -> TerminalControlRequestResult {
        guard let core else { return .unavailable }
        lastControlClaimError = nil
        let result = await core.requestControl()
        handleControlClaimResult(result)
        return result
    }

    public func reconnectNow() { core?.reconnectNow() }
    public func saveCheckpoint() async { await core?.saveCheckpoint() }
    public func clearLifecycleNotice() { lastLifecycleNotice = nil; onStateChanged?() }

    public func detach() async {
        cancelInFlightLaunch()
        if let active = core { await active.detach() }
        onStateChanged?()
    }

    @discardableResult
    public func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
        guard let active = core else {
            lastLifecycleNotice = .targetChanged
            onStateChanged?()
            return .targetChanged
        }
        let outcome = await active.close(expecting: expected)
        if outcome == .targetChanged {
            lastLifecycleNotice = .targetChanged
        }
        onStateChanged?()
        return outcome
    }

    @discardableResult
    public func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        switch mode {
        case .historyOnly:
            cancelInFlightLaunch()
            guard let active = core else {
                lastLifecycleNotice = nil
                onStateChanged?()
                return .forgotten
            }
            let outcome: TerminalForgetOutcome
            if checkpointing != nil {
                outcome = await active.forget(.historyOnly)
            } else {
                await active.detach()
                outcome = .forgotten
            }
            applyLifecycleOutcome(outcome)
            return outcome

        case .terminating(let expected):
            if isCreating || isReconciling {
                lastLifecycleNotice = .terminationUnconfirmed(
                    message: "终端正在创建或核对中，无法确认后台进程状态，已保留标签；请在后台会话列表核对。"
                )
                onStateChanged?()
                return .terminationUnconfirmed(error: nil)
            }
            if case .indeterminate = createFailure {
                lastLifecycleNotice = .terminationUnconfirmed(
                    message: "创建结果未知，后台可能仍有进程运行，已保留标签；请在后台会话列表核对。"
                )
                onStateChanged?()
                return .terminationUnconfirmed(error: nil)
            }
            guard let active = core else {
                applyLifecycleOutcome(.targetChanged)
                return .targetChanged
            }
            let outcome: TerminalForgetOutcome
            if checkpointing != nil {
                outcome = await active.forget(.terminating(expecting: expected))
            } else {
                switch await active.close(expecting: expected) {
                case .confirmedHostExit: outcome = .forgotten
                case .denied(let reason): outcome = .denied(reason: reason)
                case .attachmentEndedWithoutConfirmedExit(let error): outcome = .terminationUnconfirmed(error: error)
                case .targetChanged: outcome = .targetChanged
                }
            }
            applyLifecycleOutcome(outcome)
            return outcome
        }
    }

    /// Closes a local session tab that has NO live attachment (`currentAttachmentIdentity == nil`).
    /// Enforces §13.8.2 unconfirmed-termination guards and returns `.targetChanged` if a live
    /// attachment appeared concurrently so an unconfirmed process is never killed.
    @discardableResult
    public func closeUnattachedTab() async -> TerminalForgetOutcome {
        if isCreating || isReconciling {
            lastLifecycleNotice = .terminationUnconfirmed(
                message: "终端正在创建或核对中，无法确认后台进程状态，已保留标签；请在后台会话列表核对。"
            )
            onStateChanged?()
            return .terminationUnconfirmed(error: nil)
        }
        if case .indeterminate = createFailure {
            lastLifecycleNotice = .terminationUnconfirmed(
                message: "创建结果未知，后台可能仍有进程运行，已保留标签；请在后台会话列表核对。"
            )
            onStateChanged?()
            return .terminationUnconfirmed(error: nil)
        }
        if let active = core {
            if active.currentAttachmentIdentity != nil {
                applyLifecycleOutcome(.targetChanged)
                return .targetChanged
            }
            if case .ended(let exitCode, let error) = active.state.link {
                if exitCode != nil && error == nil {
                    let outcome: TerminalForgetOutcome = checkpointing != nil
                        ? await active.forget(.historyOnly)
                        : .forgotten
                    applyLifecycleOutcome(outcome)
                    return outcome
                }
                let outcome: TerminalForgetOutcome = .terminationUnconfirmed(error: error)
                applyLifecycleOutcome(outcome)
                return outcome
            }
            let outcome: TerminalForgetOutcome = .terminationUnconfirmed(error: nil)
            applyLifecycleOutcome(outcome)
            return outcome
        }
        if reconciledExit != nil || createdPTYSessionID == nil {
            lastLifecycleNotice = nil
            onStateChanged?()
            return .forgotten
        }
        lastLifecycleNotice = .terminationUnconfirmed(
            message: "后台终端已创建但尚未确认退出，已保留标签；请在后台会话列表核对。"
        )
        onStateChanged?()
        return .terminationUnconfirmed(error: nil)
    }

    func applyLifecycleOutcome(_ outcome: TerminalForgetOutcome) {
        switch outcome {
        case .forgotten:
            lastLifecycleNotice = nil
        case .denied(let reason):
            lastLifecycleNotice = .closeDenied(reason: reason)
        case .terminationUnconfirmed(let error):
            let detail = error?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let msg = detail.isEmpty
                ? "未能确认后台进程已退出，已保留标签；请在后台会话列表核对。"
                : "未能确认后台进程已退出（\(detail)），已保留标签；请在后台会话列表核对。"
            lastLifecycleNotice = .terminationUnconfirmed(message: msg)
        case .removalFailed(let hostExitConfirmed):
            lastLifecycleNotice = .removalFailed(hostExitConfirmed: hostExitConfirmed)
        case .targetChanged:
            lastLifecycleNotice = .targetChanged
        }
        onStateChanged?()
    }

    func handleControlClaimResult(_ result: TerminalControlRequestResult) {
        switch result {
        case .alreadyController, .submitted: lastControlClaimError = nil
        case .unavailable, .superseded: lastControlClaimError = "当前会话状态已变化，无法接管输入控制。"
        case .failed(let error): lastControlClaimError = error.message.isEmpty ? "申请输入控制失败。" : error.message
        }
        onStateChanged?()
    }
}
