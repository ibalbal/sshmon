import AppKit
import Foundation
import SwiftTerm
import SSHMonCore

extension SSHTerminalSession {
    var ownWorkingDirectoryForNewTab: String? {
        !fullRemoteDirectory.isEmpty
            ? fullRemoteDirectory
            : (!directoryTracker.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : nil)
    }

    var currentWorkingDirectoryForNewTab: String? {
        if let container = _splitContainer,
           let focused = container.focusedSession,
           focused !== self,
           let focusedDir = focused.ownWorkingDirectoryForNewTab,
           !focusedDir.isEmpty {
            return focusedDir
        }
        return ownWorkingDirectoryForNewTab
    }

    func configureTerminalCallbacks() {
        terminal.viewportChanged = { [weak self] offset, newOutput in self?.updateViewport(offset: offset, newOutput: newOutput) }
        terminal.selectionDidChange = { [weak self] selected in
            if self?.canCopy != selected { self?.canCopy = selected }
        }
        terminal.fontAdjustment = { [weak self] amount in self?.changeFont(by: amount) }
        terminal.resetFontRequested = { [weak self] in self?.resetFont() }
        terminal.clearRequested = { [weak self] in self?.clearScreen() }
        terminal.toggleOptionAsMetaRequested = { [weak self] in self?.toggleOptionAsMeta() }
        terminal.toggleCopyOnSelectRequested = { [weak self] in self?.toggleCopyOnSelect() }
        terminal.toggleAllowOSC52Requested = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        terminal.toggleAllowMouseReportingRequested = { [weak self] in self?.toggleAllowMouseReporting() }
        terminal.toggleRightClickMouseReportingRequested = { [weak self] in self?.toggleAllowRightClickMouseReporting() }
        terminal.toggleMetalRendererRequested = { [weak self] in self?.toggleMetalRenderer() }
        terminal.resetTerminalStateRequested = { [weak self] in self?.resetTerminalState() }
        terminal.clipboardCopiedFeedback = { [weak self] in self?.flashCopiedBanner() }
        terminal.splitRightRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.split(axis: .horizontal, from: self.id)
        }
        terminal.splitDownRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.split(axis: .vertical, from: self.id)
        }
        terminal.closeSplitPaneRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.closePane(self.id)
        }
        terminal.focusNextPaneRequested = { [weak self] in self?.splitContainer.focusNextPane() }
        terminal.focusPreviousPaneRequested = { [weak self] in self?.splitContainer.focusPreviousPane() }
        terminal.canSplitProvider = { [weak self] in self?.splitContainer.canSplit ?? true }
        terminal.hasSplitsProvider = { [weak self] in self?.splitContainer.hasSplits ?? false }
        terminal.canReconnectProvider = { [weak self] in
            guard let self else { return false }
            return !self.isDemo
        }
        terminal.newTabRequested = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        terminal.closeTabRequested = { [weak self] in
            guard let self else { return }
            self.closeSplitOrTab(targetSessionID: self.id)
        }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        terminal.selectTabIndexRequested = { [weak self] idx in self?.onTabShortcut?(.selectIndex(idx)) }
        terminal.multilinePasteRequested = { [weak self] text in self?.stageMultilinePaste(text) }
        terminal.reconnectRequested = { [weak self] in
            self?.reconnect()
        }
        terminal.bellTriggered = { [weak self] in self?.triggerBell() }
        terminal.outputActivityReceived = { [weak self] byteCount, altScreen in
            self?.handleOutputActivity(byteCount: byteCount, alternateScreen: altScreen)
        }
        terminal.commandLineSubmitted = { [weak self] echoedRow in
            self?.recordSubmittedCommandLine(echoedRow)
        }
        terminal.isInteractiveCLISessionProvider = { [weak self] in
            guard let self else { return false }
            return self.foregroundMode == .interactiveCLI
                || self.activityMachine.enteredInteractiveCLISession
                || !self.terminal.getTerminal().keyboardEnhancementFlags.isEmpty
                || self.oscTitleHint != .none
        }
        terminal.interruptSent = { [weak self] in
            self?.handleInterruptSent()
        }
        terminal.synchronizedOutputActiveChanged = { [weak self] active in
            self?.handleSynchronizedOutputChanged(active: active)
        }
        terminal.progressReportReceived = { [weak self] report in
            self?.handleProgressReport(report)
        }
        terminal.alternateScreenChanged = { [weak self] isAlt in
            self?.handleAlternateScreenChanged(isAlt)
        }
        terminal.getTerminal().registerOscHandler(code: 1) { [weak self] data in
            let rawTitle = String(decoding: data, as: UTF8.self)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleIconTitleOSC1(rawTitle) }
            } else {
                Task { @MainActor [weak self] in self?.handleIconTitleOSC1(rawTitle) }
            }
        }
        terminal.getTerminal().registerOscHandler(code: 133) { [weak self] data in
            let payload = String(decoding: data, as: UTF8.self)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleSemanticPromptOSC133(payload) }
            } else {
                Task { @MainActor [weak self] in self?.handleSemanticPromptOSC133(payload) }
            }
        }
        if !isDemo {
            terminal.linkStatusSummaryProvider = { [weak self] in
                guard let self, self.status == .connected || self.status == .connecting else { return nil }
                let lang = AppLanguageStore.shared
                if case .upgrading = self.directUpgradePhase {
                    let upgradingLabel = lang.tr("正在升级协议…")
                    return (lang.trFormat("当前链路：%@ · %@", self.localizedLinkModeText, upgradingLabel), false)
                }
                let rtt = self.latencyMilliseconds.map { " · \($0) ms" } ?? ""
                return (lang.trFormat("当前链路：%@%@", self.localizedLinkModeText, rtt), self.isRelayFallback)
            }
            terminal.connectionMenuAction = { [weak self] in
                guard let self else { return nil }
                let lang = AppLanguageStore.shared
                if self.status == .connected || self.status == .connecting {
                    return (lang.tr(self.isPeerDirect ? "断开直连终端" : "断开 SSH"), { [weak self] in self?.stopSinglePane() })
                } else {
                    return (lang.tr("重新连接"), { [weak self] in self?.start(focusOnConnect: true) })
                }
            }
        }
    }

    // MARK: - Split Panes & Companion Session Factory

    func makeCompanionSplitSession() -> SSHTerminalSession {
        let companion = SSHTerminalSession(
            instanceNumber: instanceNumber,
            server: server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: storedJumpHost,
            useSavedCredentials: useSavedCredentialsProvider,
            netdURLProvider: netdURLProvider,
            meshControlSocketProvider: meshControlSocketProvider,
            ensureMeshDaemonReady: ensureMeshDaemonReadyProvider,
            selfMeshNodeIDProvider: selfMeshNodeIDProvider
        )
        if companion.fontSize != fontSize || companion.fontFamily != fontFamily {
            companion.fontSize = fontSize
            companion.fontFamily = fontFamily
            companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        }
        if companion.colorTheme != colorTheme {
            companion.colorTheme = colorTheme
            companion.refreshAppearance()
        }
        if companion.optionAsMeta != optionAsMeta {
            companion.optionAsMeta = optionAsMeta
            companion.terminal.optionAsMetaKey = optionAsMeta
        }
        if companion.confirmMultilinePaste != confirmMultilinePaste {
            companion.confirmMultilinePaste = confirmMultilinePaste
            companion.terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        }
        if companion.copyOnSelect != copyOnSelect {
            companion.copyOnSelect = copyOnSelect
            companion.terminal.copyOnSelectEnabled = copyOnSelect
        }
        if companion.allowOSC52Clipboard != allowOSC52Clipboard {
            companion.allowOSC52Clipboard = allowOSC52Clipboard
            companion.terminal.allowOSC52ClipboardEnabled = allowOSC52Clipboard
        }
        if companion.allowMouseReporting != allowMouseReporting {
            companion.allowMouseReporting = allowMouseReporting
            companion.terminal.allowMouseReporting = allowMouseReporting
        }
        if companion.allowRightClickMouseReporting != allowRightClickMouseReporting {
            companion.allowRightClickMouseReporting = allowRightClickMouseReporting
            companion.terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
        }
        if companion.metalRendererEnabled != metalRendererEnabled {
            companion.metalRendererEnabled = metalRendererEnabled
            companion.terminal.metalRendererEnabled = metalRendererEnabled
        }
        if companion.autoReconnectEnabled != autoReconnectEnabled {
            companion.autoReconnectEnabled = autoReconnectEnabled
        }
        if companion.antiIdleEnabled != antiIdleEnabled {
            companion.antiIdleEnabled = antiIdleEnabled
        }
        companion.refreshDimensions()
        return companion
    }

    func wireCompanionSplitSession(_ companion: SSHTerminalSession) {
        companion.isPresented = isPresented
        companion.terminal.didBecomeFirstResponder = { [weak self, weak companion] in
            guard let self, let companion else { return }
            self.splitContainer.focus(companion.id, makeFirstResponder: false)
        }
        companion.terminal.splitRightRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.split(axis: .horizontal, from: companion.id)
        }
        companion.terminal.splitDownRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.split(axis: .vertical, from: companion.id)
        }
        companion.terminal.closeSplitPaneRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.closePane(companion.id)
        }
        companion.terminal.closeTabRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            self.closeSplitOrTab(targetSessionID: companion.id)
        }
        companion.terminal.focusNextPaneRequested = { [weak self] in
            self?.splitContainer.focusNextPane()
        }
        companion.terminal.focusPreviousPaneRequested = { [weak self] in
            self?.splitContainer.focusPreviousPane()
        }
        companion.terminal.canSplitProvider = { [weak self] in
            self?.splitContainer.canSplit ?? false
        }
        companion.terminal.hasSplitsProvider = { [weak self] in
            self?.splitContainer.hasSplits ?? false
        }
        companion.terminal.newTabRequested = { [weak self] in
            self?.onTabShortcut?(.newSameServerTab)
        }
        companion.terminal.switchTabByDeltaRequested = { [weak self] delta in
            self?.onTabShortcut?(.stepTab(delta))
        }
        companion.terminal.selectTabIndexRequested = { [weak self] idx in
            self?.onTabShortcut?(.selectIndex(idx))
        }
        companion.terminal.newTabInCurrentDirectoryRequested = { [weak self, weak companion] in
            guard let self else { return }
            if let companion {
                self.splitContainer.focus(companion.id, makeFirstResponder: false)
            }
            self.onOpenTabInCurrentDirectory?()
        }
        companion.terminal.openSFTPRequested = { [weak self] in
            self?.onOpenSFTP?()
        }
        companion.onPerformDirectUpgrade = onPerformDirectUpgrade
        companion.onUpgradePeerDirect = onUpgradePeerDirect
        companion.terminal.clipboard = terminal.clipboard
        companion.terminal.fontAdjustment = { [weak self, weak companion] amount in
            guard let self else { companion?.changeFont(by: amount); return }
            self.changeFont(by: amount)
        }
        companion.terminal.resetFontRequested = { [weak self, weak companion] in
            guard let self else { companion?.resetFont(); return }
            self.resetFont()
        }
        companion.terminal.toggleOptionAsMetaRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleOptionAsMeta(); return }
            self.toggleOptionAsMeta()
        }
        companion.terminal.toggleCopyOnSelectRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleCopyOnSelect(); return }
            self.toggleCopyOnSelect()
        }
        companion.terminal.toggleAllowOSC52Requested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowOSC52Clipboard(); return }
            self.toggleAllowOSC52Clipboard()
        }
        companion.terminal.toggleAllowMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowMouseReporting(); return }
            self.toggleAllowMouseReporting()
        }
        companion.terminal.toggleRightClickMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowRightClickMouseReporting(); return }
            self.toggleAllowRightClickMouseReporting()
        }
        companion.terminal.toggleMetalRendererRequested = { [weak self, weak companion] in
            guard let self else {
                companion?.toggleMetalRenderer()
                return
            }
            self.toggleMetalRenderer()
        }
        companion.didConnect = { [weak self] in
            self?.didConnect?()
        }
        companion.onHeuristicDirectoryChanged = { [weak self] dir in
            self?.onHeuristicDirectoryChanged?(dir)
        }
        companion.shouldLiveSyncDirectory = { [weak self, weak companion] in
            guard let self, let companion else { return false }
            return self.splitContainer.focusedSessionID == companion.id && (self.shouldLiveSyncDirectory?() ?? false)
        }
        companion.onRemoteDirectoryChanged = { [weak self, weak companion] path in
            guard let self, let companion else { return }
            let isActivePane = !self.splitContainer.hasSplits
                || self.splitContainer.focusedSessionID == companion.id
                || self.splitContainer.displaySession.id == companion.id
            if isActivePane {
                self.onRemoteDirectoryChanged?(path)
            }
        }
    }

    @discardableResult
    func splitRight() -> SSHTerminalSession? {
        splitContainer.split(axis: .horizontal)
    }

    @discardableResult
    func splitDown() -> SSHTerminalSession? {
        splitContainer.split(axis: .vertical)
    }

    func closeSplitOrTab(targetSessionID: UUID? = nil) {
        let paneID = targetSessionID ?? splitContainer.focusedSessionID
        if splitContainer.closePane(paneID) {
            return
        }
        onTabShortcut?(.closeCurrentTab)
    }

    // MARK: - Direct Upgrade State Machine & Localized Link Mode

    var canTriggerDirectUpgrade: Bool {
        onPerformDirectUpgrade != nil || onUpgradePeerDirect != nil
    }

    var linkDisplayKind: LinkDisplayKind {
        if server.peerNodeID != nil {
            return meshLinkType == .relay ? .meshRelay : .meshDirect
        }
        if server.jumpChannelID != nil || connectionDriver.jumpHost != nil {
            return .jumpSSH
        }
        return .directSSH
    }

    var localizedLinkModeText: String {
        let lang = AppLanguageStore.shared
        switch linkDisplayKind {
        case .meshDirect: return lang.tr("已直连")
        case .meshRelay: return lang.tr("中继连通")
        case .jumpSSH: return lang.tr("跳板 SSH")
        case .directSSH: return lang.tr("SSH 直连")
        }
    }

    func syncDirectUpgradeTerminalCallbacks() {
        if canTriggerDirectUpgrade {
            terminal.upgradePeerDirectRequested = { [weak self] in self?.triggerDirectUpgrade() }
        } else {
            terminal.upgradePeerDirectRequested = nil
        }
    }

    func resetDirectUpgradeState() {
        directUpgradeToken = UUID()
        directUpgradeTask?.cancel()
        directUpgradeTask = nil
        if directUpgradePhase != .idle { directUpgradePhase = .idle }
    }

    func triggerDirectUpgrade() {
        if case .upgrading = directUpgradePhase { return }
        guard let performUpgrade = onPerformDirectUpgrade else {
            onUpgradePeerDirect?()
            return
        }
        directUpgradeTask?.cancel()
        let token = UUID()
        directUpgradeToken = token
        directUpgradePhase = .upgrading
        let startedAt = ContinuousClock.now

        directUpgradeTask = Task { @MainActor [weak self] in
            let outcome = await performUpgrade()
            guard let self, !Task.isCancelled, self.directUpgradeToken == token else { return }

            let elapsed = ContinuousClock.now - startedAt
            if elapsed < .milliseconds(400) {
                try? await Task.sleep(for: .milliseconds(400) - elapsed)
            }
            guard !Task.isCancelled, self.directUpgradeToken == token else { return }
            guard self.status == .connected || self.status == .preview else {
                self.directUpgradePhase = .idle
                return
            }

            if outcome.isDirect {
                self.meshLinkType = .direct
                if let rtt = outcome.rttMillis, rtt > 0 { self.latencyMilliseconds = rtt }
                self.directUpgradePhase = .succeeded(rttMillis: outcome.rttMillis ?? self.latencyMilliseconds)
                try? await Task.sleep(for: .milliseconds(2_200))
                guard !Task.isCancelled, self.directUpgradeToken == token else { return }
                self.directUpgradePhase = .idle
            } else {
                let fallbackText = outcome.fallbackReason ?? AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继")
                self.directUpgradePhase = .fallback(fallbackText)
                try? await Task.sleep(for: .milliseconds(4_500))
                guard !Task.isCancelled, self.directUpgradeToken == token else { return }
                self.directUpgradePhase = .idle
            }
        }
    }
}
