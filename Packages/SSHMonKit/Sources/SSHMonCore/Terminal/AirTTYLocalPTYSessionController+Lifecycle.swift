import Foundation

/// Control arbitration, reconnect, checkpoint persistence, and strict §13.8.2
/// `detach`/`close`/`forget` lifecycle for `AirTTYLocalPTYSessionController`.
@MainActor
extension AirTTYLocalPTYSessionController {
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
    public func close() async -> TerminalCloseOutcome? {
        guard let active = core else { return nil }
        let outcome = await active.closeInternal()
        onStateChanged?()
        return outcome
    }

    @discardableResult
    public func forget(terminating: Bool) async -> TerminalForgetOutcome {
        if !terminating {
            cancelInFlightLaunch()
            guard let active = core else {
                lastLifecycleNotice = nil
                onStateChanged?()
                return .forgotten
            }
            let outcome: TerminalForgetOutcome
            if checkpointing != nil {
                outcome = await active.forget(terminating: false)
            } else {
                await active.detach()
                outcome = .forgotten
            }
            applyLifecycleOutcome(outcome)
            return outcome
        }

        // §13.8.2: never discard a tab while creation/reconciliation is in flight or host fate is unconfirmed.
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

        let outcome: TerminalForgetOutcome
        if checkpointing != nil {
            outcome = await active.forget(terminating: true)
        } else {
            switch await active.closeInternal() {
            case .confirmedHostExit: outcome = .forgotten
            case .denied(let reason): outcome = .denied(reason: reason)
            case .attachmentEndedWithoutConfirmedExit(let error): outcome = .terminationUnconfirmed(error: error)
            }
        }
        applyLifecycleOutcome(outcome)
        return outcome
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
