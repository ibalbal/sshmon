import AppKit
import Foundation
import SSHMonCore

extension LocalPTYSession: MacTerminalBroadcastBarrierOwning {
    func installHostBindings() {
        host.directory = { [weak self] in
            guard let self else { return nil }
            let value = self.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        host.core = { [weak self] in self?.core }
        host.onClear = { [weak self] in self?.clearScreen() }
        host.onReapplyAppearance = { [weak self] in self?.applyAppearanceToSurface(forceLayout: true) }
        host.onToggleFontLigatures = { [weak self] in self?.toggleFontLigatures() }
        host.onToggleVisualBell = { [weak self] in self?.toggleVisualBell() }
        host.onToggleOSC52 = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        host.onSelectOSC52 = { [weak self] policy in self?.setOSC52Policy(policy) }
        host.onRequestControl = { [weak self] in
            Task { @MainActor [weak self] in _ = await self?.requestControl() }
        }
        host.onNewTab = { [weak self] in self?.onNewTabRequested?() }
        host.onNewTabInDirectory = { [weak self] in self?.onNewTabInCurrentDirectoryRequested?() }
        host.onSwitchTab = { [weak self] delta in self?.onSwitchTabByDeltaRequested?(delta) }
        host.onSelectTab = { [weak self] index in self?.onSelectTabIndexRequested?(index) }
        host.onOpenCommandPalette = { [weak self] in self?.onOpenCommandPaletteRequested?() }
        host.onAppearanceChanged = { [weak self] in
            guard let self else { return }
            let resolvedDark = self.terminal.window.map {
                AppAppearanceStore.shared.resolvedIsDark(for: $0.contentView)
            } ?? self.isDarkAppearance
            self.refreshAppearance(isDark: resolvedDark)
        }
        host.attach(shell: terminal, offersSFTP: false)
        terminal.broadcastBarrierOwner = self
    }

    func confirmPendingMultilinePaste(disableFuturePrompts: Bool = false) {
        host.confirmPendingMultilinePaste(disableFuturePrompts: disableFuturePrompts)
    }

    func cancelPendingMultilinePaste() {
        host.cancelPendingMultilinePaste()
    }
}
