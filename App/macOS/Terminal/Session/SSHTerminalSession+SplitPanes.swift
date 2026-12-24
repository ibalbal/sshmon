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

    // MARK: - Split Panes & Companion Session Factory (Same-Server + Cross-Server)

    func makeCompanionSplitSession(
        for targetServer: ServerDefinition? = nil,
        paneSlot: Int = 1,
        explicitID: TerminalPaneID? = nil
    ) -> SSHTerminalSession {
        let resolvedServer = targetServer ?? server
        let companion: SSHTerminalSession
        if let customBuilt = crossServerSessionFactory?(resolvedServer, paneSlot, explicitID) {
            companion = customBuilt
        } else {
            let effectiveJump = (resolvedServer.id == server.id) ? storedJumpHost : nil
            companion = SSHTerminalSession(
                id: explicitID ?? TerminalPaneID(),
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
        companion.confirmMultilinePaste = confirmMultilinePaste
        companion.copyOnSelect = copyOnSelect
        companion.shellIntegrationAutoInject = shellIntegrationAutoInject
        companion.allowMouseReporting = allowMouseReporting
        companion.allowRightClickMouseReporting = allowRightClickMouseReporting
        companion.refreshDimensions()
        return companion
    }

    /// Hosts the tab `id` after its first pane's host is removed. The tab keeps its
    /// identity, so selections, registries and bot bindings that name it stay valid.
    func hostTab(_ id: TerminalTabID) {
        owningSplitContainer = nil
        installHostBindings()
        configureSSHOnlyCallbacks()
        _splitContainer = TerminalSplitContainer(id: id, primarySession: self)
    }

    func wireCompanionSplitSession(_ companion: SSHTerminalSession) {
        let container = splitContainer
        companion._splitContainer = nil
        companion.owningSplitContainer = container
        companion.isPresented = isPresented
        companion.onOpenCommandPalette = onOpenCommandPalette
        companion.onLayoutChanged = onLayoutChanged
        companion.onActivityStateChanged = { [weak self] in self?.onActivityStateChanged?() }
        if companion.onTerminalNotification == nil {
            companion.onTerminalNotification = { [weak self] payload in
                guard let self else { return }
                let enriched = TerminalNotificationPayload(
                    kind: payload.kind,
                    hostID: payload.hostID,
                    tabID: self.tabID,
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
        companion.host.onNewTab = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        companion.host.onSwitchTab = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        companion.host.onSelectTab = { [weak self] index in self?.onTabShortcut?(.selectIndex(index)) }
        companion.host.onNewTabInDirectory = { [weak self, weak companion] in
            if let companion { self?.splitContainer.focus(companion.id, makeFirstResponder: false) }
            self?.onOpenTabInCurrentDirectory?()
        }
        companion.host.onOpenSFTP = { [weak self] in self?.onOpenSFTP?() }
        companion.host.onOpenCommandPalette = { [weak self] in self?.onOpenCommandPalette?() }
        companion.terminal.clipboard = terminal.clipboard
        companion.terminal.browserOpener = terminal.browserOpener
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
}
