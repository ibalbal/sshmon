import Foundation

/// Control arbitration, reconnect, checkpoint persistence, and strict §13.8.2
/// `detach`/`close`/`forget` lifecycle for `AirTTYLocalPTYSessionController`.
@MainActor
extension AirTTYLocalPTYSessionController {
    func reconcileInitialControlClaim(for observedCore: TerminalSessionCore) {
        if pendingInitialControlClaim,
           case .attached(let info) = observedCore.state.link,
           let controlState = observedCore.state.controlState {
            pendingInitialControlClaim = false
            hasAttemptedInitialControlClaim = true
            if info.replacedSession || observedCore.state.shellReplacedNotice || controlState.role == .controller {
                isAwaitingInitialControlClaim = false
                initialClaimDeniedSeqBaseline = nil
            } else if let expectedPTY = createdPTYSessionID, !expectedPTY.isEmpty {
                initialClaimTask?.cancel()
                initialClaimTask = Task { @MainActor [weak self, weak observedCore] in
                    guard let observedCore else { return }
                    let outcome = await observedCore.claimInitialControlOnce(expectedPTYSessionID: expectedPTY)
                    guard let self, self.core === observedCore, !Task.isCancelled else { return }
                    self.initialClaimTask = nil
                    switch outcome.result {
                    case .alreadyController:
                        self.isAwaitingInitialControlClaim = false
                        self.initialClaimDeniedSeqBaseline = nil
                    case .submitted:
                        self.initialClaimDeniedSeqBaseline = outcome.startDeniedSeq
                        self.settleInitialControlClaimIfFinished(for: observedCore)
                    case .unavailable, .superseded, .failed:
                        self.isAwaitingInitialControlClaim = false
                        self.initialClaimDeniedSeqBaseline = nil
                    }
                    self.handleControlClaimResult(outcome.result)
                }
            } else {
                isAwaitingInitialControlClaim = false
                initialClaimDeniedSeqBaseline = nil
            }
            return
        }
        settleInitialControlClaimIfFinished(for: observedCore)
    }

    private func clearInitialControlClaimState() {
        initialClaimTask?.cancel()
        initialClaimTask = nil
        pendingInitialControlClaim = false
        isAwaitingInitialControlClaim = false
        initialClaimDeniedSeqBaseline = nil
    }

    func settleInitialControlClaimIfFinished(for observedCore: TerminalSessionCore) {
        guard isAwaitingInitialControlClaim || pendingInitialControlClaim else { return }
        if observedCore.state.canWrite || observedCore.state.controlState?.role == .controller {
            clearInitialControlClaimState()
            return
        }
        switch observedCore.state.link {
        case .ended, .reconnecting, .daemonRestarting:
            clearInitialControlClaimState()
        case .attached(let info):
            if info.replacedSession || observedCore.state.shellReplacedNotice {
                clearInitialControlClaimState()
                return
            }
            if let baseline = initialClaimDeniedSeqBaseline,
               observedCore.deliveredControlDeniedSeq != baseline || !observedCore.isRequestingControl {
                clearInitialControlClaimState()
            }
        case .connecting, .restored:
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
