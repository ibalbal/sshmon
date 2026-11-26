import AppKit
import Foundation
import UniformTypeIdentifiers
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Quick Look & External Local Editor

    var isQuickLookVisible: Bool {
        quickLookController.isPanelVisible
    }

    func toggleQuickLook(for entry: SFTPDirectoryEntry, presentPanel: Bool = true) {
        guard !entry.navigatesAsDirectory else { return }
        if presentPanel && quickLookController.shouldCloseOnToggle(for: entry) {
            quickLookController.closePanel()
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.previewInQuickLook(entry, presentPanel: presentPanel)
        }
    }

    @discardableResult
    func previewInQuickLook(_ entry: SFTPDirectoryEntry, presentPanel: Bool = true) async -> URL? {
        guard !entry.navigatesAsDirectory else { return nil }
        if let knownSize = entry.size, knownSize > SFTPQuickLookController.maxQuickLookBytes {
            errorMessage = SFTPQuickLookController.fileTooLargeMessage
            return nil
        }
        if !isDemo {
            guard status == .connected, client != nil else {
                errorMessage = "SFTP 尚未连接。"
                return nil
            }
        }
        errorMessage = ""
        let previousStatus = statusMessage
        if !isDemo {
            statusMessage = "正在准备预览：\(entry.name)…"
        }
        let staged = await quickLookController.beginPreviewRequest(
            for: entry,
            displayTitle: "\(entry.name) — \(server.displayName)",
            presentPanel: presentPanel,
            downloader: { [weak self] target, localURL in
                guard let self else { throw SFTPError.cancelled }
                try await self.downloadFileForStaging(
                    target,
                    to: localURL,
                    maxBytes: SFTPQuickLookController.maxQuickLookBytes,
                    oversizeError: SFTPStagingSecurityError.fileTooLargeForQuickLook(SFTPQuickLookController.maxQuickLookBytes)
                )
            },
            onError: { [weak self] error in
                guard let self else { return }
                self.statusMessage = previousStatus
                self.errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        )
        if staged != nil {
            statusMessage = "快速预览：\(entry.name)"
        }
        return staged
    }

    func updateQuickLookIfVisible(for entry: SFTPDirectoryEntry) {
        guard quickLookController.isPanelVisible,
              !entry.navigatesAsDirectory,
              quickLookController.currentPreviewRemotePath != entry.path else {
            return
        }
        Task { @MainActor [weak self] in
            _ = await self?.previewInQuickLook(entry, presentPanel: true)
        }
    }

    func closeQuickLook() {
        quickLookController.closePanel()
    }

    func handleQuickLookPanelKeyCode(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 126: // Up arrow
            stepSelectionInSession(by: -1)
            if let next = selectedRegularEntryForQuickLook {
                updateQuickLookIfVisible(for: next)
            }
            return true
        case 125: // Down arrow
            stepSelectionInSession(by: 1)
            if let next = selectedRegularEntryForQuickLook {
                updateQuickLookIfVisible(for: next)
            }
            return true
        default:
            return false
        }
    }

    private var selectedRegularEntryForQuickLook: SFTPDirectoryEntry? {
        filteredEntries.first { selectedPaths.contains($0.path) && !$0.navigatesAsDirectory }
    }

    private func stepSelectionInSession(by delta: Int) {
        let list = filteredEntries
        guard !list.isEmpty else { return }
        if let current = list.first(where: { selectedPaths.contains($0.path) }),
           let idx = list.firstIndex(where: { $0.path == current.path }) {
            let nextIdx = min(max(0, idx + delta), list.count - 1)
            selectedPaths = [list[nextIdx].path]
        } else {
            selectedPaths = [list[delta >= 0 ? 0 : list.count - 1].path]
        }
    }
}
