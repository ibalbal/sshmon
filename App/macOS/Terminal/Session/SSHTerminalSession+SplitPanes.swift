import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHTerminalSession {
    var ownWorkingDirectoryForNewTab: String? {
        if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
        let live = core?.state.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !live.isEmpty { return live }
        let queued = queuedInitialDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return queued.isEmpty ? nil : queued
    }

    var currentWorkingDirectoryForNewTab: String? {
        if let container = _splitContainer,
           let focused = container.focusedSession,
           focused !== self,
           focused.server.id == self.server.id,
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
        terminal.selectOSC52PolicyRequested = { [weak self] policy in self?.setOSC52Policy(policy) }
        terminal.osc52ConfirmRequested = { [weak self] text, byteCount in
            self?.stageOSC52ClipboardRequest(text: text, byteCount: byteCount)
        }
        terminal.toggleAllowMouseReportingRequested = { [weak self] in self?.toggleAllowMouseReporting() }
        terminal.toggleRightClickMouseReportingRequested = { [weak self] in self?.toggleAllowRightClickMouseReporting() }
        terminal.toggleFontLigaturesRequested = { [weak self] in self?.toggleFontLigatures() }
        terminal.toggleVisualBellRequested = { [weak self] in self?.toggleVisualBell() }
        terminal.injectShellIntegrationRequested = { [weak self] in self?.injectShellIntegrationHook() }
        terminal.resetTerminalStateRequested = { [weak self] in self?.resetTerminalState() }
        terminal.clipboardCopiedFeedback = { [weak self] in self?.flashCopiedBanner() }
        terminal.semanticCommandStateChangedHandler = { [weak self] in self?.refreshStickyCommandBanner() }
        terminal.currentDirectoryProvider = { [weak self] in self?.ownWorkingDirectoryForNewTab }
        terminal.semanticLinkOpened = { [weak self] hit, rawLink, params in
            self?.handleSemanticLinkHit(hit, rawLink: rawLink, params: params) ?? false
        }
        terminal.openRemoteFileInQuickLookRequested = { [weak self] path in
            self?.openRemoteFileFromTerminal(path: path, preferQuickLook: true)
        }
        terminal.openLocalhostDirectRequested = { [weak self] url in
            self?.terminal.browserOpener(url)
        }
        terminal.openCommandPaletteRequested = onOpenCommandPalette
        terminal.toggleBroadcastInputRequested = { [weak self] in
            guard let self else { return }
            (self.owningSplitContainer ?? self.splitContainer).toggleBroadcastInput()
        }
        terminal.isBroadcastInputActiveProvider = { [weak self] in
            guard let self else { return false }
            return (self.owningSplitContainer ?? self.splitContainer).isBroadcastInputEnabled
        }
        terminal.broadcastTargetsProvider = { [weak self] in
            guard let self else { return [] }
            return (self.owningSplitContainer ?? self._splitContainer)?.broadcastSiblingShells(excluding: self.id) ?? []
        }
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
            self.requestCloseSplitPane(self.id)
        }
        terminal.focusNextPaneRequested = { [weak self] in self?.splitContainer.focusNextPane() }
        terminal.focusPreviousPaneRequested = { [weak self] in self?.splitContainer.focusPreviousPane() }
        terminal.canSplitProvider = { [weak self] in self?.splitContainer.canSplit ?? true }
        terminal.hasSplitsProvider = { [weak self] in self?.splitContainer.hasSplits ?? false }
        terminal.canReconnectProvider = { [weak self] in self?.reconnectAction != nil }
        terminal.newTabRequested = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        terminal.closeTabRequested = { [weak self] in
            guard let self else { return }
            self.closeSplitOrTab(targetSessionID: self.id)
        }
        terminal.detachSessionRequested = { [weak self] in self?.onDetachRequested?() }
        terminal.forgetSessionRequested = { [weak self] in self?.onForgetRequested?() }
        terminal.requestControlRequested = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in _ = await self?.requestControl() }
        }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        terminal.selectTabIndexRequested = { [weak self] idx in self?.onTabShortcut?(.selectIndex(idx)) }
        terminal.multilinePasteRequested = { [weak self] pending in self?.stageMultilinePaste(pending) }
        terminal.pasteDeliveryFeedback = { [weak self] _, message in
            self?.showStatusToast(message, durationMilliseconds: 3_000)
        }
        terminal.reconnectRequested = { [weak self] in self?.reconnect() }

        if !isDemo {
            terminal.linkStatusSummaryProvider = { [weak self] in
                guard let self, self.status == .connected || self.status == .connecting else { return nil }
                let lang = AppLanguageStore.shared
                guard let summary = self.routeSource.summary(languageCode: lang.resolvedLanguageCode) else { return nil }
                return (lang.trFormat("当前链路：%@%@", summary, ""), self.isRelayFallback)
            }
            terminal.connectionMenuAction = { [weak self] in
                guard let self else { return nil }
                let lang = AppLanguageStore.shared
                if self.status != .connected && self.status != .connecting, self.reconnectAction != nil {
                    return (lang.tr("重新连接"), { [weak self] in self?.reconnect() })
                }
                return nil
            }
        }
    }

    // MARK: - Split Panes & Companion Session Factory (Same-Server + Cross-Server)

    func makeCompanionSplitSession(
        for targetServer: ServerDefinition? = nil,
        paneSlot: Int = 1,
        explicitID: UUID? = nil
    ) -> SSHTerminalSession {
        let resolvedServer = targetServer ?? server
        let companion: SSHTerminalSession
        if let customBuilt = crossServerSessionFactory?(resolvedServer, paneSlot, explicitID) {
            companion = customBuilt
        } else {
            let effectiveJump = (resolvedServer.id == server.id) ? storedJumpHost : nil
            companion = SSHTerminalSession(
                id: explicitID ?? UUID(),
                instanceNumber: instanceNumber,
                server: resolvedServer,
                isDemo: isDemo,
                jumpHost: effectiveJump,
                useSavedCredentials: useSavedCredentialsProvider,
                connectionService: connectionService,
                ensureMeshDaemonReady: ensureMeshDaemonReadyProvider,
                appearanceStore: appearanceStore,
                checkpoints: checkpoints,
                checkpointingProvider: checkpointingProvider,
                hostingResolverProvider: hostingResolverProvider,
                closeConfirmation: closeConfirmation
            )
        }
        if crossServerSessionFactory == nil && resolvedServer.id == server.id {
            companion.originalBinding = originalBinding
        }
        companion.splitPaneSlot = max(1, paneSlot)
        if let explicitDark = lastExplicitIsDarkAppearance {
            companion.refreshAppearance(isDark: explicitDark)
        }
        companion.optionAsMeta = optionAsMeta
        companion.terminal.optionAsMetaKey = optionAsMeta
        companion.confirmMultilinePaste = confirmMultilinePaste
        companion.terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        companion.copyOnSelect = copyOnSelect
        companion.terminal.copyOnSelectEnabled = copyOnSelect
        companion.shellIntegrationAutoInject = shellIntegrationAutoInject
        companion.allowMouseReporting = allowMouseReporting
        companion.terminal.allowMouseReporting = allowMouseReporting
        companion.allowRightClickMouseReporting = allowRightClickMouseReporting
        companion.terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
        companion.refreshDimensions()
        return companion
    }

    func wireCompanionSplitSession(_ companion: SSHTerminalSession) {
        let container = splitContainer
        companion.owningSplitContainer = container
        companion.isPresented = isPresented
        companion.onOpenCommandPalette = onOpenCommandPalette
        companion.onDetachRequested = onDetachRequested
        companion.onForgetRequested = onForgetRequested
        companion.onLayoutChanged = onLayoutChanged
        companion.onActivityStateChanged = { [weak self] in self?.onActivityStateChanged?() }
        if companion.onTerminalNotification == nil {
            companion.onTerminalNotification = { [weak self] payload in
                guard let self else { return }
                let enriched = TerminalNotificationPayload(
                    kind: payload.kind,
                    hostID: payload.hostID,
                    tabID: self.id,
                    paneID: payload.paneID,
                    hostName: payload.hostName,
                    title: payload.title,
                    body: payload.body
                )
                self.onTerminalNotification?(enriched)
            }
        }
        if companion.server.id == server.id {
            if companion.sftpSessionProvider == nil { companion.sftpSessionProvider = sftpSessionProvider }
            if companion.ephemeralPortForwarder == nil { companion.ephemeralPortForwarder = ephemeralPortForwarder }
            if companion.existingBoundLocalPortProvider == nil { companion.existingBoundLocalPortProvider = existingBoundLocalPortProvider }
        }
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
            self.requestCloseSplitPane(companion.id)
        }
        companion.terminal.closeTabRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            self.closeSplitOrTab(targetSessionID: companion.id)
        }
        companion.terminal.focusNextPaneRequested = { [weak self] in self?.splitContainer.focusNextPane() }
        companion.terminal.focusPreviousPaneRequested = { [weak self] in self?.splitContainer.focusPreviousPane() }
        companion.terminal.canSplitProvider = { [weak self] in self?.splitContainer.canSplit ?? false }
        companion.terminal.hasSplitsProvider = { [weak self] in self?.splitContainer.hasSplits ?? false }
        companion.terminal.toggleBroadcastInputRequested = { [weak self] in self?.splitContainer.toggleBroadcastInput() }
        companion.terminal.isBroadcastInputActiveProvider = { [weak self] in self?.splitContainer.isBroadcastInputEnabled ?? false }
        companion.terminal.broadcastTargetsProvider = { [weak self, weak companion] in
            guard let self, let companion else { return [] }
            return self.splitContainer.broadcastSiblingShells(excluding: companion.id)
        }
        companion.terminal.newTabRequested = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        companion.terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        companion.terminal.selectTabIndexRequested = { [weak self] idx in self?.onTabShortcut?(.selectIndex(idx)) }
        companion.terminal.newTabInCurrentDirectoryRequested = { [weak self, weak companion] in
            guard let self else { return }
            if let companion { self.splitContainer.focus(companion.id, makeFirstResponder: false) }
            self.onOpenTabInCurrentDirectory?()
        }
        companion.terminal.openSFTPRequested = { [weak self] in self?.onOpenSFTP?() }
        companion.terminal.clipboard = terminal.clipboard
        companion.terminal.browserOpener = terminal.browserOpener
        companion.terminal.toggleOptionAsMetaRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleOptionAsMeta(); return }
            self.toggleOptionAsMeta()
        }
        companion.terminal.toggleCopyOnSelectRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleCopyOnSelect(); return }
            self.toggleCopyOnSelect()
        }
        companion.terminal.toggleAllowMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowMouseReporting(); return }
            self.toggleAllowMouseReporting()
        }
        companion.terminal.toggleRightClickMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowRightClickMouseReporting(); return }
            self.toggleAllowRightClickMouseReporting()
        }
        companion.didConnect = { [weak self] in self?.didConnect?() }
        companion.shouldLiveSyncDirectory = { [weak self, weak companion] in
            guard let self, let companion, companion.server.id == self.server.id else { return false }
            let isActivePane = !self.splitContainer.hasSplits
                || self.splitContainer.focusedSessionID == companion.id
                || self.splitContainer.displaySession.id == companion.id
            guard isActivePane else { return false }
            return self.shouldLiveSyncDirectory?() ?? false
        }
        companion.onRemoteDirectoryChanged = { [weak self, weak companion] path in
            guard let self, let companion, companion.server.id == self.server.id else { return }
            let isActivePane = !self.splitContainer.hasSplits
                || self.splitContainer.focusedSessionID == companion.id
                || self.splitContainer.displaySession.id == companion.id
            if isActivePane {
                self.onRemoteDirectoryChanged?(path)
            }
        }
        companion.onHeuristicDirectoryChanged = { [weak self, weak companion] path in
            guard let self, let companion, companion.server.id == self.server.id else { return }
            let isActivePane = !self.splitContainer.hasSplits
                || self.splitContainer.focusedSessionID == companion.id
                || self.splitContainer.displaySession.id == companion.id
            if isActivePane {
                self.onHeuristicDirectoryChanged?(path)
            }
        }
    }

    @discardableResult
    func splitRight(server targetServer: ServerDefinition? = nil) -> SSHTerminalSession? {
        splitContainer.split(axis: .horizontal, server: targetServer)
    }

    @discardableResult
    func splitDown(server targetServer: ServerDefinition? = nil) -> SSHTerminalSession? {
        splitContainer.split(axis: .vertical, server: targetServer)
    }

    func requestCloseSplitPane(_ paneID: UUID, in preferredWindow: NSWindow? = nil) {
        guard splitContainer.hasSplits, let pane = splitContainer.session(for: paneID) else {
            onTabShortcut?(.closeCurrentTab)
            return
        }
        if pane.isDemo || pane.core == nil {
            _ = splitContainer.removeUnstartedOrDemoPane(paneID)
            return
        }
        if let identity = pane.currentAttachmentIdentity {
            closeConfirmation.confirmCloseSplitPane(
                title: pane.tabServerTitle,
                paneID: paneID,
                identity: identity,
                in: preferredWindow ?? pane.terminal.window ?? terminal.window
            ) { [weak self] confirmation in
                Task { @MainActor [weak self] in
                    _ = await self?.splitContainer.closePaneConfirmed(paneID, confirmation: confirmation)
                }
            }
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.splitContainer.closeUnattachedPane(paneID)
        }
    }

    func closeSplitOrTab(targetSessionID: UUID? = nil) {
        let paneID = targetSessionID ?? splitContainer.focusedSessionID
        if splitContainer.hasSplits && splitContainer.contains(paneID) {
            requestCloseSplitPane(paneID)
            return
        }
        onTabShortcut?(.closeCurrentTab)
    }
}
