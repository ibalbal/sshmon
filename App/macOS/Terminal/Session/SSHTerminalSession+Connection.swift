import AppKit
import Foundation
import SwiftTerm
import SSHMonCore
import SSHMonSSHMac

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
                    pane.start(focusOnConnect: false)
                }
            }
            let targetPane = self.splitContainer.activeSession(fallback: self)
            if focus {
                targetPane.terminal.requestFocusWhenAttached()
            }
        }
    }

    func reconnect() {
        guard !isDemo else { return }
        if status == .connected || status == .connecting {
            stopInternal(userInitiated: false, clearAutoReconnectState: true)
        }
        start(focusOnConnect: true)
    }

    func start(focusOnConnect: Bool = false) {
        startInternal(focusOnConnect: focusOnConnect, allowsAuthenticationInteraction: true, fromAutoReconnect: false)
    }

    func startInternal(
        focusOnConnect: Bool,
        allowsAuthenticationInteraction: Bool,
        fromAutoReconnect: Bool
    ) {
        guard !isDemo, status != .connecting, status != .connected else { return }
        let wasEndedOrFailed = (status == .ended || status == .failed)
        let preservedPromptDir = (queuedCommandAfterConnect != nil) ? directoryTracker.oscPromptDirectory : ""
        let preservedLastDir = lastConnectedDirectory
        let priorAutoReconnectAttempt = autoReconnectAttempt
        stopInternal(userInitiated: false, clearAutoReconnectState: !fromAutoReconnect)
        userInitiatedStop = false
        lastConnectedDirectory = preservedLastDir
        if fromAutoReconnect {
            isAutoReconnecting = true
            autoReconnectAttempt = priorAutoReconnectAttempt
        }
        hasStarted = true
        hasInjectedShellIntegration = false
        hasReceivedNativeOSC133 = false
        remoteDirectory = ""
        fullRemoteDirectory = ""
        setOSCPromptDirectory(preservedPromptDir)
        activeCommand = ""
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        TerminalApprovalRegistry.shared.remove(paneID: id)
        status = .connecting
        message = ""
        terminal.acceptsShellInput = false
        terminal.resetSyncedPtyDimensions()
        if wasEndedOrFailed {
            terminal.resetTerminalModesPreservingHistory()
            let reconnectLabel = fromAutoReconnect ? "正在自动重连" : "正在重新连接"
            terminal.feed(text: "\r\n\u{1b}[90m─── \(reconnectLabel) \(cleanLabel(server.displayName)) ───\u{1b}[0m\r\n")
        }
        connectionDriver.startConnection(
            terminal: terminal,
            focusOnConnect: isPresented && focusOnConnect,
            allowsAuthenticationInteraction: allowsAuthenticationInteraction,
            syncViewportBeforeStart: { [weak self] in self?.syncViewportBeforeProcessStart() },
            onConnected: { [weak self] credentialWarning in
                guard let self else { return }
                self.cancelAutoReconnectState()
                self.status = .connected
                self.terminal.acceptsShellInput = true
                self.terminal.syncPtyWindowSizeIfNeeded()
                self.startLatencyMonitoring()
                self.startAntiIdleIfNeeded()
                self.didConnect?()
                self.flushQueuedCommandIfNeeded()
                self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
                if fromAutoReconnect && self.isPresented,
                   let window = self.terminal.window, window.isKeyWindow {
                    self.terminal.requestFocusWhenAttached()
                }
                if credentialWarning {
                    self.message = "已连接；凭据未能保存到钥匙串。"
                }
            },
            onLinkTypeChanged: { [weak self] linkType in
                guard let self else { return }
                let previousLink = self.meshLinkType
                if previousLink != linkType {
                    self.meshLinkType = linkType
                    if previousLink != .disconnected && linkType != .disconnected {
                        self.terminal.syncPtyWindowSizeIfNeeded(force: true)
                        self.terminal.performSurfaceActivationRefresh(forceFullRedraw: false)
                    }
                }
            },
            onFailed: { [weak self] cleanedMessage in
                guard let self else { return }
                self.stopAntiIdle()
                self.latencyMilliseconds = nil
                self.meshLinkType = .disconnected
                self.status = .failed
                self.message = cleanedMessage
                self.terminal.feed(text: "\r\n\u{1b}[38;5;180m\(cleanedMessage.replacingOccurrences(of: "\n", with: "\r\n"))\u{1b}[0m\r\n")
                if fromAutoReconnect {
                    if Self.shouldAbortAutoReconnect(for: cleanedMessage) {
                        self.cancelAutoReconnectState()
                    } else {
                        self.scheduleAutoReconnect(nextAttempt: self.autoReconnectAttempt + 1)
                    }
                }
            },
            onDisconnected: { [weak self] exitCode, errorMessage in
                guard let self else { return }
                self.processTerminated(source: self.terminal, exitCode: exitCode)
                if exitCode != 0, let errorMessage, !errorMessage.isEmpty {
                    let cleaned = SSHOutputSanitizer.clean(errorMessage)
                    if !cleaned.isEmpty {
                        self.message = cleaned
                    }
                }
            }
        )
    }

    func stopSinglePane() {
        stopInternal(userInitiated: true, clearAutoReconnectState: true)
    }

    func stop() {
        _splitContainer?.stopAllCompanionsAndReset()
        stopInternal(userInitiated: true, clearAutoReconnectState: true)
    }

    func stopInternal(userInitiated: Bool, clearAutoReconnectState: Bool) {
        if userInitiated { userInitiatedStop = true }
        if clearAutoReconnectState { cancelAutoReconnectState() }
        stopAntiIdle()
        cancelActivityTimers()
        bellToken = UUID(); bellTask?.cancel(); bellTask = nil
        copiedBannerToken = UUID(); copiedBannerTask?.cancel(); copiedBannerTask = nil
        statusToastToken = UUID(); statusToastTask?.cancel(); statusToastTask = nil
        if copiedBannerVisible { copiedBannerVisible = false }
        overlayState.statusToastMessage = nil
        overlayState.pendingOSC52Clipboard = nil
        overlayState.pendingLocalhostForward = nil
        overlayState.stickyCommandBanner = nil
        if userInitiated {
            let hadEphemeralForwards = !overlayState.activeEphemeralForwards.isEmpty
            overlayState.activeEphemeralForwards.removeAll()
            if hadEphemeralForwards {
                onCleanupEphemeralPortForwards?()
            }
            fallbackOwnedSFTPSession?.stop()
        }
        directoryTracker.resetForStop()
        if !tabState.oscPromptDirectory.isEmpty { tabState.oscPromptDirectory = "" }
        if bellActive { bellActive = false }
        remoteDirectory = ""
        fullRemoteDirectory = ""
        activeCommand = ""
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        meshLinkType = .disconnected
        if !isDemo { latencyMilliseconds = nil }
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        TerminalApprovalRegistry.shared.remove(paneID: id)
        pendingMultilinePaste = nil
        terminal.cancelPendingFocusRequest()
        terminal.cancelPendingResizeWork()
        terminal.resetSyncedPtyDimensions()
        connectionDriver.cancelAll(terminateTerminal: terminal)
        if !isDemo { status = hasStarted ? .ended : .idle }
        reconcileActivityTransition()
    }

    func cancelAutoReconnect() {
        userInitiatedStop = true
        cancelAutoReconnectState()
    }

    func cancelAutoReconnectState() {
        autoReconnectToken = UUID()
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        if isAutoReconnecting { isAutoReconnecting = false }
        if autoReconnectAttempt != 0 { autoReconnectAttempt = 0 }
    }

    func triggerAutoReconnectIfNeeded() {
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.triggerAutoReconnectIfNeeded()
            }
        }
        guard !isDemo, autoReconnectEnabled, !userInitiatedStop, hasStarted, status == .failed else { return }
        guard !Self.shouldAbortAutoReconnect(for: message) else { return }
        scheduleAutoReconnect(nextAttempt: 1, immediate: true)
    }

    static let autoReconnectDelaysSeconds = [2, 4, 8, 15, 30]

    func scheduleAutoReconnect(nextAttempt: Int = 1, immediate: Bool = false) {
        guard !isDemo, autoReconnectEnabled, !userInitiatedStop else { return }
        guard nextAttempt <= Self.autoReconnectDelaysSeconds.count else {
            cancelAutoReconnectState()
            return
        }
        autoReconnectTask?.cancel()
        let token = UUID()
        autoReconnectToken = token
        isAutoReconnecting = true
        autoReconnectAttempt = nextAttempt
        let delaySec = immediate ? 0 : Self.autoReconnectDelaysSeconds[nextAttempt - 1]
        autoReconnectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.autoReconnectToken == token {
                    self.autoReconnectTask = nil
                }
            }
            if delaySec > 0 {
                do { try await Task.sleep(for: .seconds(delaySec)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.autoReconnectToken == token else { return }
            guard self.autoReconnectEnabled, !self.userInitiatedStop, self.status == .failed || self.status == .ended else {
                self.cancelAutoReconnectState()
                return
            }
            if self.persistentSessionMode == .off,
               self.queuedCommandAfterConnect == nil,
               let dir = self.lastConnectedDirectory,
               !dir.isEmpty, dir != "~",
               let cdCmd = Self.buildInitialDirectoryCommand(dir) {
                self.queuedCommandAfterConnect = (cdCmd, true)
            }
            self.startInternal(focusOnConnect: false, allowsAuthenticationInteraction: false, fromAutoReconnect: true)
        }
    }

    static func shouldAbortAutoReconnect(for errorMessage: String) -> Bool {
        let lower = errorMessage.lowercased()
        let fatalKeywords = [
            "permission denied", "authentication", "password", "passphrase",
            "host key", "known_hosts", "fingerprint", "publickey", "unknown peer",
            "local machine over the mesh tunnel", "local pty directly", "mesh tunnel loopback",
            "密码", "口令", "认证", "身份验证", "主机密钥", "指纹", "已取消", "配置无效", "拒绝访问",
            "未知节点", "连接本机自身", "本地 pty 直接运行", "无需经远端组网隧道回环"
        ]
        return fatalKeywords.contains { lower.contains($0) }
    }

    var canSendShellAntiIdleKeepalive: Bool {
        guard status == .connected,
              terminal.acceptsShellInput,
              !terminal.isAlternateScreen,
              !isStreamingOutput,
              foregroundMode == .shellPrompt,
              !activityMachine.isInteractiveSessionContext,
              !terminal.isCursorHidden else {
            return false
        }
        let term = terminal.getTerminal()
        guard term.keyboardEnhancementFlags.isEmpty,
              term.mouseMode == .off,
              !term.isSynchronizedOutputActive else {
            return false
        }
        let typingIdle = terminal.lastUserTypingAt.map { ContinuousClock.now - $0 >= .seconds(55) } ?? true
        let outputIdle = terminal.lastLiveOutputAt.map { ContinuousClock.now - $0 >= .seconds(55) } ?? true
        return typingIdle && outputIdle
    }

    func startAntiIdleIfNeeded() {
        stopAntiIdle()
        guard !isDemo, antiIdleEnabled, status == .connected else { return }
        let token = UUID()
        antiIdleToken = token
        antiIdleTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.antiIdleToken == token { self.antiIdleTask = nil }
            }
            while let self, !Task.isCancelled, self.antiIdleToken == token, self.antiIdleEnabled, self.status == .connected {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard !Task.isCancelled, self.antiIdleToken == token, self.antiIdleEnabled, self.status == .connected else { return }
                if self.canSendShellAntiIdleKeepalive {
                    self.terminal.sendKeepaliveBytes([0x00])
                }
            }
        }
    }

    func stopAntiIdle() {
        antiIdleToken = UUID()
        antiIdleTask?.cancel()
        antiIdleTask = nil
    }

    func startLatencyMonitoring() {
        guard !isDemo, status == .connected else { return }
        connectionDriver.startLatencyMonitoring(
            isConnected: { [weak self] in self?.status == .connected },
            isPresented: { [weak self] in self?.isPresented == true },
            onMeasured: { [weak self] measured, measuredLinkType in
                guard let self else { return }
                if let measuredLinkType, self.meshLinkType != measuredLinkType {
                    self.meshLinkType = measuredLinkType
                }
                if let measured, self.latencyMilliseconds != measured {
                    self.latencyMilliseconds = measured
                }
            }
        )
    }

    func handleNetworkOrWakeChange() {
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.handleNetworkOrWakeChange()
            }
        }
        guard !isDemo, status == .connected else { return }
        connectionDriver.handleNetworkOrWakeChange(
            terminal: terminal,
            isConnected: { [weak self] in self?.status == .connected },
            onBroken: { [weak self] reason in
                guard let self else { return }
                self.stopAntiIdle()
                if let dir = self.currentWorkingDirectoryForNewTab, !dir.isEmpty {
                    self.lastConnectedDirectory = dir
                }
                self.latencyMilliseconds = nil
                self.meshLinkType = .disconnected
                self.status = .failed
                self.message = reason
                self.remoteDirectory = ""
                self.terminal.resetSyncedPtyDimensions()
                self.terminal.resetTerminalModesPreservingHistory()
                self.terminal.feed(text: "\r\n\u{1b}[90m连接已中断。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
                if self.autoReconnectEnabled && !self.userInitiatedStop {
                    self.scheduleAutoReconnect(nextAttempt: 1)
                }
            }
        )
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

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard status == .connected else { return }
        if let dir = currentWorkingDirectoryForNewTab, !dir.isEmpty {
            lastConnectedDirectory = dir
        }
        stopAntiIdle()
        connectionDriver.stopLatencyMonitoring()
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        cancelActivityTimers()
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        TerminalApprovalRegistry.shared.remove(paneID: id)
        remoteDirectory = ""
        fullRemoteDirectory = ""
        setOSCPromptDirectory("")
        activeCommand = ""
        status = exitCode == 0 ? .ended : .failed
        message = exitCode == 0 ? "" : "SSH 会话已中断，输出已保留。"
        terminal.acceptsShellInput = false
        terminal.cancelPendingResizeWork()
        terminal.resetSyncedPtyDimensions()
        connectionDriver.disconnectActiveConnection()
        terminal.resetTerminalModesPreservingHistory()
        terminal.feed(text: "\r\n\u{1b}[90m会话已结束。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
        reconcileActivityTransition()
        if !isDemo && !userInitiatedStop && exitCode != 0 && autoReconnectEnabled {
            scheduleAutoReconnect(nextAttempt: 1)
        }
    }
}
