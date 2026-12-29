import AppKit
import Foundation
import Observation
import SSHMonCore
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - Connection, Cold Restore, Deferred Attach & Lifecycle (`TerminalSessionCore`)

    func prepareViewport(windowSize: CGSize, monitorWidth: CGFloat, sftpWidth: CGFloat = 0) {
        guard _splitContainer?.hasSplits != true else { return }
        let monitorDivider: CGFloat = monitorWidth > 0.5 ? 1 : 0
        let sftpDivider: CGFloat = sftpWidth > 0.5 ? 1 : 0
        let paneWidth = windowSize.width - monitorWidth - sftpWidth - monitorDivider - sftpDivider
        let targetWidth = max(200, floor(paneWidth - 24))
        let targetHeight = max(80, floor(windowSize.height - 72))
        let targetFrame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        if terminal.superview == nil, terminal.frame.size != targetFrame.size {
            terminal.frame = targetFrame
            terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            refreshDimensions()
        }
        let display = splitContainer.displaySession
        if display !== self, display.terminal.superview == nil, display.terminal.frame.size != targetFrame.size {
            display.terminal.frame = targetFrame
            display.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            display.refreshDimensions()
        }
    }

    func activate(in window: NSWindow, focus: Bool = false) {
        setHasStarted(true)
        rebindPresentedSurfaceIfNeeded()
        let initialTargetPane = splitContainer.displaySession
        if focus {
            initialTargetPane.terminal.requestFocusWhenAttached()
        }
        if focus && isPresented && window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        if isPresented && window.isVisible {
            startActivatedDisplayPaneIfReady(focus: focus)
            return
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isPresented, window.isVisible else { return }
            self.startActivatedDisplayPaneIfReady(focus: focus)
        }
    }

    private func startActivatedDisplayPaneIfReady(focus: Bool) {
        let pane = splitContainer.displaySession
        pane.refreshDimensions()
        if pane.isAwaitingDeferredAttach {
            pane.attachIfDeferred()
        } else if pane.core == nil, pane.status == .idle {
            if pane.isDemo { pane.showPreview() }
            else { pane.start(focusOnConnect: focus) }
        }
        if focus { pane.terminal.requestFocusWhenAttached() }
    }

    var canStartConnection: Bool {
        !isDemo && connectionService != nil && connectionError?.code != .policyDenied
    }

    /// Expedite a running transport's own retry. Never opens a new shell.
    func retryTransport() {
        core?.reconnectNow()
    }

    func attachIfDeferred() {
        let selected = splitContainer.displaySession
        guard selected.attachmentTrigger == .selection,
              let activeCore = selected.core, activeCore.isAwaitingDeferredAttach else { return }
        Task { @MainActor [weak activeCore] in
            _ = await activeCore?.attachIfDeferred()
        }
    }

    func start(focusOnConnect: Bool = false) {
        guard !isDemo else {
            showPreview()
            return
        }
        guard status == .idle || status == .ended || status == .failed || isHistoryOnly,
              connectionError?.code != .policyDenied else { return }
        openCore(
            read: nil,
            intent: .new,
            restorationMode: .automatic,
            focusOnConnect: focusOnConnect
        )
    }

    /// Starts a live attachment with an explicitly supplied connection target and credential source.
    func start(
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?,
        focusOnConnect: Bool = false
    ) {
        guard !isDemo else {
            showPreview()
            return
        }
        openCore(
            read: nil,
            intent: .new,
            restorationMode: .automatic,
            focusOnConnect: focusOnConnect,
            explicitTarget: target,
            explicitCredentialSource: credentialSource
        )
    }

    /// Cold-restores this pane from a verified checkpoint or live hosted PTY (`P2-00` §13.9, User Ruling C).
    func startRestored(
        read: AirTTYCheckpointRead?,
        intent: AirTTYTerminalOpenIntent,
        restorationMode: TerminalRestorationMode
    ) {
        guard !isDemo else { return }
        setHasStarted(true)
        let effectiveRead = isSharedGuestSession ? nil : read
        let plan = MacPaneRestore(read: effectiveRead, intent: intent, mode: restorationMode, trigger: attachmentTrigger)
        attachmentTrigger = plan.trigger
        openCore(
            read: effectiveRead,
            intent: plan.intent,
            restorationMode: plan.mode,
            focusOnConnect: false
        )
    }

    func showPreview() {
        guard isDemo else { return }
        if core != nil, status == .preview { return }
        setHasStarted(true)
        let dir = queuedInitialDirectory ?? (compactDirectoryLabel.isEmpty ? "~" : compactDirectoryLabel)
        terminal.recomputeLayoutAndCommitIfNeeded(force: false)
        let transport = DemoTerminalPTYTransport(
            scenario: .remotePreview(hostDisplayName: server.displayName, initialDirectory: dir),
            initialSize: currentPTYSize
        )
        installAndStartCore(
            transport: transport,
            read: nil,
            intent: .new,
            restorationMode: .automatic,
            checkpointing: nil,
            hostingResolver: DemoTerminalHostingResolver(),
            provenance: .remote
        )
        status = .preview
    }

    var currentPTYSize: TerminalSize {
        let layout = terminal.currentLayout
        return TerminalSize(cols: max(2, layout.columns), rows: max(1, layout.rows))
    }

    private func openCore(
        read: AirTTYCheckpointRead?,
        intent: AirTTYTerminalOpenIntent,
        restorationMode: TerminalRestorationMode,
        focusOnConnect: Bool,
        explicitTarget: AirTTYConnectionTarget? = nil,
        explicitCredentialSource: (any AirTTYCredentialSource)? = nil
    ) {
        setHasStarted(true)
        message = ""
        connectionError = nil
        streamDenial = nil
        lastControlClaimError = nil
        lastLifecycleNotice = nil
        sessionSnapshot = nil
        linkChrome.reconnectStartedAt = nil
        focusOnNextConnection = focusOnConnect
        startupSettledAttachmentIdentity = nil
        lastSettledSemanticBlockID = 0
        pendingSemanticBaselineTask?.cancel()
        pendingSemanticBaselineTask = nil
        hasInjectedShellIntegration = false
        terminal.recomputeLayoutAndCommitIfNeeded(force: false)
        refreshDimensions()

        guard let connectionService else {
            let err = AirTTYConnError(code: .daemonUnavailable, message: "连接服务尚未就绪。", stage: .channel)
            connectionError = err
            status = .failed
            message = err.message
            return
        }

        do {
            let target: AirTTYConnectionTarget
            let credentialSource: (any AirTTYCredentialSource)?
            if let explicitTarget {
                target = explicitTarget
                credentialSource = explicitCredentialSource
            } else {
                (target, credentialSource) = try connectionParameters()
            }
            let checkpointing = checkpointingProvider()
            updateCheckpointPolicyNote(for: checkpointing)
            let hostingResolver = hostingResolverProvider()
            // The PTY belongs to this pane, which can later host or join another tab.
            let labels: [String: String] = [
                "paneId": id.uuidString,
                "serverId": server.id.uuidString,
                "paneSlot": String(splitPaneSlot)
            ]
            let attachment = AirTTYTerminalAttachment(
                service: connectionService,
                target: target,
                size: currentPTYSize,
                term: "xterm-256color",
                name: tabServerTitle,
                labels: labels,
                credentialSource: credentialSource,
                requestContext: .init(source: .foreground, owner: id.rawValue)
            )
            installAndStartCore(
                transport: attachment,
                read: read,
                intent: intent,
                restorationMode: restorationMode,
                checkpointing: checkpointing,
                hostingResolver: hostingResolver,
                provenance: target.local ? .local : .remote
            )
        } catch {
            let connErr = (error as? AirTTYConnError)
                ?? AirTTYConnError(code: .internal, message: error.localizedDescription, retryable: false)
            connectionError = connErr
            status = .failed
            message = AppLanguageStore.shared.tr("SSH 会话已中断，输出已保留。")
        }
    }

    private func installAndStartCore(
        transport: any TerminalPTYTransport,
        read: AirTTYCheckpointRead?,
        intent: AirTTYTerminalOpenIntent,
        restorationMode: TerminalRestorationMode,
        checkpointing: TerminalCheckpointContext?,
        hostingResolver: any TerminalHostingResolver,
        provenance: TerminalSessionProvenance
    ) {
        if let previous = core {
            Task { @MainActor in await previous.detach() }
        }
        coreGeneration &+= 1
        lastObservedBellCount = 0
        lastObservedSemanticRevision = 0
        lastObservedRouteKind = nil
        lastDeliveredQuotaHint = nil

        let nextCore = TerminalSessionCore(
            id: id.rawValue,
            transport: transport,
            appearance: appearanceStore,
            checkpoints: checkpoints,
            checkpointing: checkpointing,
            hostingResolver: hostingResolver,
            restoring: read,
            restorationMode: restorationMode,
            opening: intent,
            initialSize: currentPTYSize,
            provenance: provenance,
            platformCallbacks: makePlatformCallbacks()
        )
        installCore(nextCore)
        host.bind(driver: nextCore, surfaceHost: surfaceView)
        observeCore(nextCore)
        nextCore.start()
        applyCoreStateProjection(nextCore)
    }

    private func observeCore(_ observedCore: TerminalSessionCore) {
        withObservationTracking {
            _ = observedCore.state
            _ = observedCore.parsedShellGeneration
            _ = observedCore.isRequestingControl
            _ = observedCore.lastReconnectFailure
            _ = observedCore.hostedPTYSessionID
        } onChange: { [weak self, weak observedCore] in
            Task { @MainActor [weak self, weak observedCore] in
                guard let self, let observedCore, self.core === observedCore else { return }
                self.observeCore(observedCore)
                self.applyCoreStateProjection(observedCore)
            }
        }
    }

    func applyCoreStateProjection(_ observedCore: TerminalSessionCore) {
        stateProjectionCount &+= 1
        let attachment = TerminalOpenTab.Attachment(observing: observedCore, previous: directoryAttachment)
        if attachment != directoryAttachment { directoryAttachment = attachment }
        let state = observedCore.state
        let previousStatus = status
        let previousActivity = tabState.activityState

        if isDemo {
            switch state.link {
            case .ended:
                status = .ended
            case .attached(let info):
                if status == .idle { status = .preview }
                deliverQueuedStartupCommandsIfWritable(observedCore, attachedInfo: info)
            default:
                if status == .idle { status = .preview }
            }
        } else {
            switch state.link {
            case .restored:
                status = state.isHistoryOnly ? .ended : .connecting
                linkChrome.reconnectStartedAt = nil
            case .connecting:
                status = .connecting
                linkChrome.reconnectStartedAt = nil
            case .reconnecting(let attempt, _):
                status = .connecting
                if linkChrome.reconnectStartedAt == nil {
                    linkChrome.reconnectStartedAt = .now
                }
                if sessionSnapshot?.state != .reconnecting(attempt: attempt) {
                    sessionSnapshot = AirTTYSessionSnapshot(
                        route: sessionSnapshot?.route,
                        state: .reconnecting(attempt: attempt)
                    )
                }
            case .daemonRestarting:
                status = .daemonRestarting
                sessionSnapshot = nil
                linkChrome.reconnectStartedAt = nil
                captureSemanticBaselineIfNeeded(from: observedCore)
            case .attached(let info):
                let handshakeSettled = state.controlState != nil
                status = handshakeSettled ? .connected : .connecting
                linkChrome.reconnectStartedAt = nil
                connectionError = nil
                streamDenial = nil
                if handshakeSettled, sessionSnapshot?.route != info.route || sessionSnapshot?.state != .connected {
                    lastObservedRouteKind = info.route.kind
                    sessionSnapshot = AirTTYSessionSnapshot(
                        route: info.route,
                        state: .connected
                    )
                    onConnectionPhaseChange?()
                }
                if info.replacedSession && startupSettledAttachmentIdentity != observedCore.currentAttachmentIdentity {
                    hasInjectedShellIntegration = false
                    if observedCore.metrics.parsedShellGeneration != info.shellGeneration {
                        captureSemanticBaselineIfNeeded(from: observedCore)
                    }
                }
                if handshakeSettled && previousStatus != .connected {
                    if focusOnNextConnection && isPresented {
                        terminal.requestFocusWhenAttached()
                    }
                    focusOnNextConnection = false
                    didConnect?()
                }
                deliverQueuedStartupCommandsIfWritable(observedCore, attachedInfo: info)
            case .ended(let exitCode, let error):
                linkChrome.reconnectStartedAt = nil
                sessionSnapshot = nil
                connectionError = error
                if let error, error.code == .policyDenied || error.reason != nil {
                    streamDenial = error
                }
                if state.isHistoryOnly {
                    status = .ended
                    message = ""
                } else if error == nil && (exitCode ?? 0) == 0 {
                    status = hasStarted ? .ended : .idle
                    message = ""
                } else if error?.code == .sessionNotFound {
                    status = .ended
                    message = ""
                } else {
                    status = .failed
                    message = AppLanguageStore.shared.tr("SSH 会话已中断，输出已保留。")
                }
                if previousStatus == .connected {
                    onConnectionPhaseChange?()
                }
            }
        }

        // Update single-source directory, title, alt-screen, scroll, bell, and activity projections.
        let liveDir = state.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !liveDir.isEmpty && liveDir != fullRemoteDirectory {
            fullRemoteDirectory = liveDir
            remoteDirectory = TerminalSessionPresentation.shortenDirectory(liveDir, username: server.username)
            onRemoteDirectoryChanged?(liveDir)
        }

        let liveTitle = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isDemo || !liveTitle.isEmpty {
            if activeCommand != liveTitle {
                activeCommand = liveTitle
            }
        }

        if tabState.inAlternateScreen != state.modes.alternateScreen {
            tabState.inAlternateScreen = state.modes.alternateScreen
        }

        syncDisplayedDimensions()
        host.syncViewportFitState()

        let nextActivity = TerminalSessionPresentation.tabActivityState(from: state.activity)
        if tabState.activityState != nextActivity {
            tabState.activityState = nextActivity
            if !isPresented && previousActivity == .runningCommand
                && (nextActivity == .idlePrompt || nextActivity == .interactiveIdle || nextActivity == .waitingApproval) {
                hasCompletedUnreadTask = true
            }
            if !isPresented && nextActivity == .waitingApproval {
                requestUserAttentionIfUnfocused()
                emitTerminalNotification(
                    kind: .waitingApproval,
                    title: "AI 待拍板确认",
                    body: state.approvalHint?.summary ?? cleanLabel(server.displayName)
                )
            }
            TerminalApprovalRegistry.shared.sync(session: self)
            onActivityStateChanged?()
        } else if nextActivity == .waitingApproval {
            TerminalApprovalRegistry.shared.sync(session: self)
        }

        if state.bellCount > lastObservedBellCount {
            lastObservedBellCount = state.bellCount
            triggerBell()
        }

        if state.semanticRevision != lastObservedSemanticRevision {
            lastObservedSemanticRevision = state.semanticRevision
            refreshStickyCommandBanner()
        }

        if let hint = state.quotaHint {
            if hint != lastDeliveredQuotaHint {
                lastDeliveredQuotaHint = hint
                forwardQuotaHintIfNeeded(hint, from: observedCore)
            }
        } else {
            lastDeliveredQuotaHint = nil
        }

        if let accessScope = state.controlState != nil ? attachedAccessScope(from: state) : nil,
           accessScope == .guest {
            checkpointPolicyNote = "共享访客 · 不保存画面"
        }
    }
}
