import AppKit
import Foundation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Control Arbitration, Detach, Confirm-Target Forget & Logout Revocation

    @discardableResult
    func requestControl() async -> TerminalControlRequestResult {
        guard let activeCore = core else { return .unavailable }
        lastControlClaimError = nil
        let result = await activeCore.requestControl()
        switch result {
        case .alreadyController, .submitted:
            lastControlClaimError = nil
        case .unavailable, .superseded:
            lastControlClaimError = "当前会话状态已变化，无法接管输入控制。"
        case .failed(let error):
            lastControlClaimError = error.message.isEmpty ? "申请输入控制失败。" : error.message
        }
        return result
    }

    func saveCheckpoint() async {
        for pane in splitContainer.panes {
            await pane.core?.saveCheckpoint()
        }
    }

    /// Unbinds the rendering Surface across all split panes when closing a window while keeping
    /// the live session running in background (zero detach, zero termination).
    func unbindPresentedSurface() {
        for pane in splitContainer.panes {
            pane.terminal.unbindSurface()
        }
    }

    /// Rebinds the rendering Surface across all split panes when re-presented in a window.
    func rebindPresentedSurfaceIfNeeded() {
        for pane in splitContainer.panes {
            pane.terminal.rebindSurfaceIfNeeded()
        }
    }

    func detachSinglePane() async {
        await core?.detach()
        resetTransientUIAfterTeardown()
    }

    func detach() async {
        for pane in splitContainer.panes {
            await pane.detachSinglePane()
        }
    }

    @discardableResult
    func forgetHistoryOnly() async -> TerminalForgetOutcome {
        guard let activeCore = core else {
            lastLifecycleNotice = nil
            resetTransientUIAfterTeardown()
            return .forgotten
        }
        let outcome = await activeCore.forget(.historyOnly)
        applyForgetOutcome(outcome)
        return outcome
    }

    @discardableResult
    func terminateAndForget(confirmed: MacConfirmedTermination) async -> TerminalForgetOutcome {
        guard let activeCore = core,
              let expected = confirmed.expectedIdentity(for: id) else {
            applyForgetOutcome(.targetChanged)
            return .targetChanged
        }
        let outcome = await activeCore.forget(.terminating(expecting: expected))
        applyForgetOutcome(outcome)
        return outcome
    }

    @discardableResult
    func closeUnattachedPane() async -> TerminalForgetOutcome {
        guard let activeCore = core else {
            lastLifecycleNotice = nil
            resetTransientUIAfterTeardown()
            return .forgotten
        }
        if activeCore.currentAttachmentIdentity != nil {
            applyForgetOutcome(.targetChanged)
            return .targetChanged
        }
        if isDemo || activeCore.state.isHistoryOnly {
            let outcome = await activeCore.forget(.historyOnly)
            applyForgetOutcome(outcome)
            return outcome
        }
        if case .ended(let exitCode, let error) = activeCore.state.link {
            if exitCode != nil && error == nil {
                let outcome = await activeCore.forget(.historyOnly)
                applyForgetOutcome(outcome)
                return outcome
            }
            if error?.code == .sessionNotFound {
                let outcome = await activeCore.forget(.historyOnly)
                applyForgetOutcome(outcome)
                return outcome
            }
            let outcome: TerminalForgetOutcome = .terminationUnconfirmed(error: error)
            applyForgetOutcome(outcome)
            return outcome
        }
        let outcome = await activeCore.forget(.historyOnly)
        applyForgetOutcome(outcome)
        return outcome
    }

    func applyForgetOutcome(_ outcome: TerminalForgetOutcome) {
        switch outcome {
        case .forgotten:
            lastLifecycleNotice = nil
            resetTransientUIAfterTeardown()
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
    }

    func clearLifecycleNotice() {
        lastLifecycleNotice = nil
    }

    /// Synchronous logout / account-switch revocation (`P2-05C.plan.md` §2.2(4)):
    /// unbinds surface immediately (clearing snapshots & layers) and clears all displayed account state.
    func revokeRenderAccessAndUnbind() {
        terminal.unbind()
        if let active = core {
            installCore(nil)
            Task { @MainActor in await active.detach() }
        }
        activeCommand = ""
        remoteDirectory = ""
        fullRemoteDirectory = ""
        message = ""
        connectionError = nil
        streamDenial = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        checkpointPolicyNote = nil
        resetTransientUIAfterTeardown()
        status = .ended
    }

    func stopSinglePane() {
        sessionSnapshot = nil
        status = .ended
        if let activeCore = core {
            Task { @MainActor in await activeCore.detach() }
        }
        resetTransientUIAfterTeardown()
    }

    func stop() {
        _splitContainer?.stopAllCompanionsAndReset()
        stopSinglePane()
    }

    func shutdown() async {
        for pane in splitContainer.panes {
            await pane.detachSinglePane()
        }
    }

    func resetTransientUIAfterTeardown() {
        overlayState.activeEphemeralForwards.removeAll()
        onCleanupEphemeralPortForwards?()
        fallbackOwnedSFTPSession?.stop()
        TerminalApprovalRegistry.shared.remove(paneID: id)
        bellToken = UUID(); bellTask?.cancel(); bellTask = nil
        copiedBannerToken = UUID(); copiedBannerTask?.cancel(); copiedBannerTask = nil
        statusToastToken = UUID(); statusToastTask?.cancel(); statusToastTask = nil
        copiedBannerVisible = false
        bellActive = false
        overlayState.statusToastMessage = nil
        overlayState.pendingOSC52Clipboard = nil
        overlayState.pendingLocalhostForward = nil
        overlayState.stickyCommandBanner = nil
        overlayState.pendingMultilinePaste = nil
        overlayState.reconnectStartedAt = nil
        broadcastPasteBarrier = nil
        terminal.cancelPendingFocusRequest()
        terminal.cancelPendingResizeWork()
    }

    func setHasStarted(_ value: Bool) {
        if hasStarted != value { hasStarted = value }
        if canvasState.hasStarted != value { canvasState.hasStarted = value }
    }

    func attachedAccessScope(from state: TerminalSessionState) -> AirTTYAttachAccessScope? {
        if case .attached(let info) = state.link { return info.accessScope }
        return nil
    }

    func updateCheckpointPolicyNote(for context: TerminalCheckpointContext?) {
        guard let context else {
            checkpointPolicyNote = nil
            return
        }
        switch context.policy {
        case .persist:
            checkpointPolicyNote = nil
        case .doNotPersist(.guestOfShare):
            checkpointPolicyNote = "共享访客 · 不保存画面"
        case .doNotPersist(.sensitive):
            checkpointPolicyNote = "敏感会话 · 不保存画面"
        case .doNotPersist(.unverifiedAccount):
            checkpointPolicyNote = nil
        }
    }

    func captureSemanticBaselineIfNeeded(from observedCore: TerminalSessionCore) {
        pendingSemanticBaselineTask = Task { @MainActor [weak observedCore] in
            guard let observedCore else { return 0 }
            let snap = await observedCore.semanticSnapshot()
            return snap.blocks.last?.id ?? 0
        }
    }

    func deliverQueuedStartupCommandsIfWritable(
        _ observedCore: TerminalSessionCore,
        attachedInfo: AirTTYTerminalAttachedInfo
    ) {
        guard observedCore.state.canWrite,
              let identity = observedCore.currentAttachmentIdentity,
              let target = observedCore.writeTarget else { return }
        guard observedCore.metrics.parsedShellGeneration == attachedInfo.shellGeneration else { return }
        guard startupSettledAttachmentIdentity != identity else { return }
        startupSettledAttachmentIdentity = identity

        let shouldCheckHook = !isDemo
            && shellIntegrationAutoInject
            && persistentSessionMode == .off
            && !attachedInfo.resumed
        let baselineTask = pendingSemanticBaselineTask
        pendingSemanticBaselineTask = nil
        var trailingPayloads: [TerminalDeliveryRequest] = []
        if !isDemo,
           let dir = queuedInitialDirectory,
           let cdCmd = TerminalSessionPresentation.buildInitialDirectoryCommand(dir) {
            queuedInitialDirectory = nil
            trailingPayloads.append(.text("\(cdCmd)\r"))
        }
        if let queued = queuedCommandAfterConnect {
            queuedCommandAfterConnect = nil
            let payload = queued.execute ? "\(queued.command)\r" : queued.command
            trailingPayloads.append(.text(payload))
        }
        guard shouldCheckHook || !trailingPayloads.isEmpty else { return }
        let trailing = trailingPayloads
        Task { @MainActor [weak self, weak observedCore] in
            guard let self, let observedCore, self.core === observedCore else { return }
            if let baselineTask {
                let baseline = await baselineTask.value
                if baseline > self.lastSettledSemanticBlockID {
                    self.lastSettledSemanticBlockID = baseline
                }
            }
            var payloads: [TerminalDeliveryRequest] = []
            if shouldCheckHook {
                let snapshot = await observedCore.semanticSnapshot()
                guard self.core === observedCore else { return }
                let latestBlockID = snapshot.blocks.last?.id ?? 0
                let hasNativeOSC133 = latestBlockID > self.lastSettledSemanticBlockID
                if latestBlockID > self.lastSettledSemanticBlockID {
                    self.lastSettledSemanticBlockID = latestBlockID
                }
                guard observedCore.currentAttachmentIdentity == identity else { return }
                if !hasNativeOSC133 {
                    self.hasInjectedShellIntegration = true
                    let bootstrap = TerminalShellIntegration.buildZeroInvasionBootstrapCommand(shell: .auto)
                    payloads.append(.bytes(Data("\(bootstrap)\r".utf8)))
                }
            }
            guard observedCore.currentAttachmentIdentity == identity else { return }
            payloads.append(contentsOf: trailing)
            guard !payloads.isEmpty else { return }
            for request in payloads {
                let result = await observedCore.deliver(request, to: target)
                if case .written = result { continue }
                break
            }
        }
    }

    func forwardQuotaHintIfNeeded(_ hint: TerminalQuotaHint, from observedCore: TerminalSessionCore) {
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

    func makePlatformCallbacks() -> TerminalSessionPlatformCallbacks {
        TerminalSessionPlatformCallbacks(
            clipboardCopy: { [weak self] request in
                Task { @MainActor [weak self] in
                    self?.terminal.handleOSC52ClipboardCopy(request)
                }
            },
            notification: { [weak self] title, body in
                Task { @MainActor [weak self] in
                    self?.handleOSC777Notification(title: title, body: body)
                }
            },
            sizeChanged: { [weak self] size in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.columns = size.cols
                    self.rows = size.rows
                }
            },
            reconnectFailed: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.showStatusToast(AppLanguageStore.shared.trFormat("重新连接失败：%@", cleanLabel(error.message)))
                }
            },
            inputFollowRequested: { [weak self] in
                self?.terminal.returnToLatest()
            },
            commandFinished: { [weak self] completion in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if completion.blockID > self.lastSettledSemanticBlockID {
                        self.lastSettledSemanticBlockID = completion.blockID
                    }
                    self.refreshStickyCommandBanner()
                    self.onCommandFinished?(completion)
                }
            }
        )
    }
}
