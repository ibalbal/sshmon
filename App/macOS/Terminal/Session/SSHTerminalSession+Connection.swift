import AppKit
import Foundation
import SwiftTerm
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Connection & Viewport Lifecycle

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
            refreshDimensions()
        }
        let display = splitContainer.displaySession
        if display !== self, display.terminal.superview == nil, display.terminal.frame.size != targetFrame.size {
            display.terminal.frame = targetFrame
            display.refreshDimensions()
        }
    }

    func syncViewportBeforeProcessStart() {
        if !terminal.geometrySuspended {
            terminal.window?.contentView?.layoutSubtreeIfNeeded()
        }
        refreshDimensions()
    }

    func activate(in window: NSWindow, focus: Bool = false) {
        hasStarted = true
        let initialTargetPane = splitContainer.activeSession(fallback: self)
        if focus {
            initialTargetPane.terminal.requestFocusWhenAttached()
        }
        if focus && isPresented && window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isPresented, window.isVisible else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            let activePanes = self.splitContainer.panes
            for pane in activePanes {
                pane.applyMetalRendererPreference()
                pane.refreshDimensions()
                if pane.isDemo {
                    pane.showPreview()
                    pane.terminal.performSurfaceActivationRefresh(forceFullRedraw: false)
                } else {
                    if pane.status == .connected {
                        pane.didConnect?()
                        pane.terminal.performSurfaceActivationRefresh(forceFullRedraw: false)
                        pane.terminal.syncPtyWindowSizeIfNeeded()
                    }
                    if pane.status == .idle { pane.start() }
                }
            }
            let targetPane = self.splitContainer.activeSession(fallback: self)
            if focus {
                targetPane.terminal.requestFocusWhenAttached()
            }
        }
    }

    var canStartConnection: Bool {
        !isDemo && connectionDriver.service != nil && connectionError?.code != .policyDenied
    }

    var reconnectStartedAt: ContinuousClock.Instant? { overlayState.reconnectStartedAt }
    var reconnectWaitDuration: Duration? { reconnectStartedAt.map { $0.duration(to: .now) } }

    func reconnect() {
        guard canStartConnection else { return }
        if isAutoReconnecting {
            connectionDriver.reconnectNow()
        } else if status == .connected {
            if connectionDriver.handle?.ptySessionID != nil {
                reattach()
            } else {
                connectionDriver.close()
                openConnection(focusOnConnect: true, replacingAttachment: false)
            }
        } else {
            start(focusOnConnect: true)
        }
    }

    /// Replaces the current attachment while preserving a managed PTY and its output offset.
    func reattach() {
        guard canStartConnection, connectionDriver.handle?.ptySessionID != nil,
              status == .connected || isAutoReconnecting else { return }
        openConnection(focusOnConnect: true, replacingAttachment: true)
    }

    func start(focusOnConnect: Bool = false) {
        guard !isDemo, status == .idle || status == .ended || status == .failed,
              connectionError?.code != .policyDenied else { return }
        openConnection(focusOnConnect: focusOnConnect, replacingAttachment: false)
    }

    private func openConnection(focusOnConnect: Bool, replacingAttachment: Bool) {
        status = .connecting
        hasStarted = true
        message = ""
        connectionError = nil
        connectionLifecycle = nil
        overlayState.reconnectStartedAt = nil
        directoryTracker.cancelProbe()
        terminal.acceptsShellInput = false
        terminal.resetSyncedPtyDimensions()
        focusOnNextConnection = focusOnConnect
        if !replacingAttachment {
            hasInjectedShellIntegration = false
            hasReceivedNativeOSC133 = false
        }
        if connectionDriver.handle == nil {
            lastInputNotice = nil
            lastDiscardedInput = nil
        }
        syncViewportBeforeProcessStart()
        do {
            let target = try connectionTarget()
            let size = TerminalSize(cols: max(20, terminal.getTerminal().cols), rows: max(5, terminal.getTerminal().rows))
            connectionDriver.open(target, size: size, for: self, focusOnConnect: isPresented && focusOnConnect)
        } catch {
            finishConnection(error: error)
        }
    }

    func applyConnectionSnapshot(_ snapshot: AirTTYSessionSnapshot) {
        let previouslyConnected = status == .connected
        let wasReconnecting = isAutoReconnecting
        connectionLifecycle = snapshot.state
        if let route = snapshot.route, route != connectionRoute {
            connectionRoute = route
            latencyMilliseconds = route.hasKnownRTT ? route.rttMs : nil
            let previousLink = meshLinkType
            meshLinkType = switch route.kind {
            case .meshRelay: .relay
            case .lan, .meshDirect: .direct
            default: .disconnected
            }
            if previouslyConnected, previousLink != meshLinkType {
                terminal.syncPtyWindowSizeIfNeeded(force: true)
                terminal.performSurfaceActivationRefresh(forceFullRedraw: false)
            }
        }
        switch snapshot.state.phase {
        case .connecting:
            if previouslyConnected { beginReconnectStatus() }
        case .reconnecting:
            beginReconnectStatus()
        case .connected:
            overlayState.reconnectStartedAt = nil
            status = .connected
            guard !previouslyConnected else { return }
            terminal.syncPtyWindowSizeIfNeeded()
            if focusOnNextConnection && isPresented { terminal.requestFocusWhenAttached() }
            focusOnNextConnection = false
            if wasReconnecting, isPresented, terminal.window?.isKeyWindow == true {
                terminal.requestFocusWhenAttached()
            }
            didConnect?()
            if connectionDriver.handle?.resumed != true || wasReconnecting {
                flushQueuedCommandIfNeeded()
            }
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
        case .failed, .closed:
            // waitExit is authoritative for the reason, and buffered output still needs to render.
            break
        }
    }

    private func beginReconnectStatus() {
        if overlayState.reconnectStartedAt == nil { overlayState.reconnectStartedAt = .now }
        status = .connecting
    }

    func stopSinglePane() {
        stopInternal()
    }

    func stop() {
        _splitContainer?.stopAllCompanionsAndReset()
        stopInternal()
    }

    func shutdown() async {
        for pane in splitContainer.panes {
            await pane.connectionDriver.shutdown()
            pane.resetAfterStop()
        }
    }

    private func stopInternal() {
        connectionDriver.close()
        resetAfterStop()
    }

    private func resetAfterStop() {
        let hadEphemeralForwards = !overlayState.activeEphemeralForwards.isEmpty
        overlayState.activeEphemeralForwards.removeAll()
        if hadEphemeralForwards { onCleanupEphemeralPortForwards?() }
        fallbackOwnedSFTPSession?.stop()
        bellToken = UUID(); bellTask?.cancel(); bellTask = nil
        copiedBannerToken = UUID(); copiedBannerTask?.cancel(); copiedBannerTask = nil
        statusToastToken = UUID(); statusToastTask?.cancel(); statusToastTask = nil
        copiedBannerVisible = false
        bellActive = false
        overlayState.statusToastMessage = nil
        overlayState.pendingOSC52Clipboard = nil
        overlayState.pendingLocalhostForward = nil
        overlayState.stickyCommandBanner = nil
        terminal.cancelPendingFocusRequest()
        finishConnection()
    }

    func finishConnection(exitCode: Int32? = nil, error: (any Error)? = nil) {
        directoryTracker.resetForStop()
        cancelActivityTimers()
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        TerminalApprovalRegistry.shared.remove(paneID: id)
        remoteDirectory = ""
        fullRemoteDirectory = ""
        if !tabState.oscPromptDirectory.isEmpty { tabState.oscPromptDirectory = "" }
        activeCommand = ""
        pendingMultilinePaste = nil
        connectionRoute = nil
        overlayState.reconnectStartedAt = nil
        queuedInputBytes = 0
        terminal.acceptsShellInput = false
        terminal.inProcessCallbacks = nil
        terminal.cancelPendingResizeWork()
        terminal.resetSyncedPtyDimensions()
        meshLinkType = .disconnected
        if !isDemo {
            latencyMilliseconds = nil
            connectionError = error.map { error in
                if let failure = error as? AirTTYConnError { return failure }
                return AirTTYConnError(code: .internal, message: error.localizedDescription, retryable: false)
            }
            let ended = connectionError?.code == .sessionNotFound || (error == nil && (exitCode ?? 0) == 0)
            status = ended ? (hasStarted ? .ended : .idle) : .failed
            message = if status == .failed {
                AppLanguageStore.shared.tr("SSH 会话已中断，输出已保留。")
            } else {
                ""
            }
            terminal.resetTerminalModesPreservingHistory()
        }
        reconcileActivityTransition()
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        finishConnection(exitCode: exitCode)
    }

    func showPreview() {
        guard isDemo, !previewShown else { return }
        previewShown = true
        hasStarted = true; status = .preview
        if server.peerNodeID != nil && meshLinkType == .disconnected {
            meshLinkType = .direct
        }
        latencyMilliseconds = isPeerDirect ? 5 : (server.peerNodeID != nil ? 12 : 18)
        if directoryTracker.oscPromptDirectory.isEmpty {
            setOSCPromptDirectory("~")
        }
        let promptDir = compactDirectoryLabel.isEmpty ? "~" : compactDirectoryLabel
        terminal.feed(text: """
        \u{1b}[90mDEMO · 终端外观预览，未连接服务器\u{1b}[0m\r
        \r
        \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m~\u{1b}[0m$ \u{1b}]133;B\u{07}uptime\r
        \u{1b}]133;C\u{07} 14:42:08 up 12 days, 3:21, load average: 0.84, 0.72, 0.65\r
        \u{1b}]133;D;0\u{07}\r
        \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:~$ \u{1b}]133;B\u{07}docker ps\r
        \u{1b}]133;C\u{07}CONTAINER ID   IMAGE         STATUS       NAMES\r
        9e2b6a71c3f0   node:22       Up 3 days    api-server\r
        42c8d6ab09e1   postgres:16   Up 12 days   postgres\r
        7a13b924de08   redis:7       Up 3 days    redis\r
        \u{1b}]133;D;0\u{07}\r
        \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m\(promptDir)\u{1b}[0m$ \u{1b}]133;B\u{07}
        """)
    }

}
