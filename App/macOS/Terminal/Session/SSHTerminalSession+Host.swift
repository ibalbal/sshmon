import AppKit
import Foundation
import SSHMonCore

extension SSHTerminalSession {
    /// Shared shell callbacks. Safe to call again when this session takes over a tab.
    func installHostBindings() {
        host.directory = { [weak self] in self?.ownWorkingDirectoryForNewTab }
        host.linkOverride = { [weak self] hit, rawLink, params in
            self?.handleSemanticLinkHit(hit, rawLink: rawLink, params: params) ?? false
        }
        host.core = { [weak self] in self?.core }
        host.onClear = { [weak self] in self?.clearScreen() }
        host.onReapplyAppearance = { [weak self] in self?.applyCurrentConfiguration(forceLayout: true) }
        host.onToggleFontLigatures = { [weak self] in self?.toggleFontLigatures() }
        host.onToggleVisualBell = { [weak self] in self?.toggleVisualBell() }
        host.onToggleOSC52 = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        host.onSelectOSC52 = { [weak self] policy in self?.setOSC52Policy(policy) }
        host.onRequestControl = { [weak self] in
            Task { @MainActor [weak self] in _ = await self?.requestControl() }
        }
        host.onNewTab = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        host.onSwitchTab = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        host.onSelectTab = { [weak self] index in self?.onTabShortcut?(.selectIndex(index)) }
        host.onAppearanceChanged = { [weak self] in self?.refreshAppearance() }
        host.onLocalViewportSizeChanged = { [weak self] _ in self?.syncDisplayedDimensions() }
        if owningSplitContainer == nil {
            host.onNewTabInDirectory = onOpenTabInCurrentDirectory == nil
                ? nil
                : { [weak self] in self?.onOpenTabInCurrentDirectory?() }
            host.onOpenCommandPalette = onOpenCommandPalette
            host.onOpenSFTP = onOpenSFTP
        }
        host.attach(shell: terminal, offersSFTP: true)
    }

    /// Callbacks that have no This Mac equivalent: shell-integration injection, SFTP files,
    /// localhost port forward, and the SSH route menu.
    func configureSSHOnlyCallbacks() {
        terminal.injectShellIntegrationRequested = { [weak self] in self?.injectShellIntegrationHook() }
        terminal.openRemoteFileInQuickLookRequested = { [weak self] path in
            self?.openRemoteFileFromTerminal(path: path, preferQuickLook: true)
        }
        terminal.openLocalhostDirectRequested = { [weak self] url in
            self?.terminal.browserOpener(url)
        }
        guard !isDemo else {
            terminal.linkStatusSummaryProvider = nil
            terminal.connectionMenuAction = nil
            return
        }
        terminal.linkStatusSummaryProvider = { [weak self] in
            guard let self, self.status == .connected || self.status == .connecting else { return nil }
            let lang = AppLanguageStore.shared
            guard let summary = self.routeSource.summary(languageCode: lang.resolvedLanguageCode) else { return nil }
            return (lang.trFormat("当前链路：%@%@", summary, ""), self.isRelayFallback)
        }
        terminal.connectionMenuAction = { [weak self] in
            guard let self else { return nil }
            let lang = AppLanguageStore.shared
            if self.isAutoReconnecting || self.status == .daemonRestarting {
                return (lang.tr("立即重试连接"), { [weak self] in self?.retryTransport() })
            }
            return nil
        }
    }
}
