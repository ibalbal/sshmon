import AppKit
import Foundation
import SSHMonCore

extension MacTerminalHostBinding {
    // MARK: - Paste, copy, toast, OSC 52

    func showStatusToast(_ text: String, durationMilliseconds: Int = 2_400) {
        statusToastTask?.cancel()
        overlay.statusToastMessage = text
        let token = UUID()
        statusToastToken = token
        statusToastTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.statusToastToken == token { self.statusToastTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(durationMilliseconds)) } catch { return }
            guard let self, !Task.isCancelled, self.statusToastToken == token else { return }
            if self.overlay.statusToastMessage == text {
                self.overlay.statusToastMessage = nil
            }
        }
    }

    func flashCopiedBanner() {
        copiedBannerTask?.cancel()
        if !overlay.copiedBannerVisible { overlay.copiedBannerVisible = true }
        let token = UUID()
        copiedBannerToken = token
        copiedBannerTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.copiedBannerToken == token { self.copiedBannerTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
            guard let self, !Task.isCancelled, self.copiedBannerToken == token else { return }
            if self.overlay.copiedBannerVisible { self.overlay.copiedBannerVisible = false }
        }
    }

    func stageMultilinePaste(_ pending: PendingTerminalPaste) {
        overlay.pendingMultilinePaste = pending
    }

    /// Clears the confirmation before delivery. The paste already names its write target.
    func confirmPendingMultilinePaste(disableFuturePrompts: Bool = false) {
        guard let staged = overlay.pendingMultilinePaste else { return }
        overlay.pendingMultilinePaste = nil
        if disableFuturePrompts {
            applyConfirmMultilinePaste(false, persist: true, propagate: true)
        }
        let shell = shell
        pasteDelivery = Task { @MainActor [weak shell] in
            guard !Task.isCancelled, let shell else { return .rejected(.closed) }
            return await shell.confirmPendingMultilinePaste(staged)
        }
    }

    func cancelPendingMultilinePaste() {
        overlay.pendingMultilinePaste = nil
        shell?.window?.makeFirstResponder(shell)
    }

    func stageOSC52ClipboardRequest(text: String, byteCount: Int) {
        guard !text.isEmpty else { return }
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ↵ ")
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .replacingOccurrences(of: "\r", with: " ↵ ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = String(cleanLabel(singleLine).prefix(80))
        overlay.pendingOSC52Clipboard = PendingOSC52ClipboardRequest(
            id: UUID(),
            text: text,
            byteCount: byteCount,
            preview: preview.isEmpty ? "(\(byteCount) B)" : preview
        )
    }

    func confirmPendingOSC52Clipboard(id: UUID, alwaysAllow: Bool = false) {
        guard let pending = overlay.pendingOSC52Clipboard, pending.id == id, let shell else { return }
        overlay.pendingOSC52Clipboard = nil
        if alwaysAllow { onSelectOSC52?(.allow) }
        shell.clipboard.clearContents()
        shell.clipboard.setString(pending.text, forType: .string)
        flashCopiedBanner()
        shell.window?.makeFirstResponder(shell)
    }

    func dismissPendingOSC52Clipboard(id: UUID) {
        guard let pending = overlay.pendingOSC52Clipboard, pending.id == id else { return }
        overlay.pendingOSC52Clipboard = nil
        shell?.window?.makeFirstResponder(shell)
    }

    // MARK: - Preferences

    func applySavedPreferences() {
        guard persistsPreferences else { return }
        let defaults = preferenceDefaults
        applyOptionAsMeta(SSHTerminalAppearance.preferredOptionAsMeta(defaults: defaults), persist: false, propagate: false)
        applyConfirmMultilinePaste(
            SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: defaults),
            persist: false,
            propagate: false
        )
        applyCopyOnSelect(SSHTerminalAppearance.preferredCopyOnSelect(defaults: defaults), persist: false, propagate: false)
        applyAllowMouseReporting(
            SSHTerminalAppearance.preferredAllowMouseReporting(defaults: defaults),
            persist: false,
            propagate: false
        )
        applyAllowRightClickMouseReporting(
            SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: defaults),
            persist: false,
            propagate: false
        )
    }

}
