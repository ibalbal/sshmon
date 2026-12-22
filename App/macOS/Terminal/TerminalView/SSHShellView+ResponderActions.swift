import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Selection Copy & Responder Actions

    @discardableResult
    func copySelectionToClipboard(ifGenerationMatches expectedGeneration: UInt64? = nil) async -> Bool {
        guard let driver, let selected = await driver.selectedText(), !selected.isEmpty else {
            return false
        }
        if let expectedGeneration, selectionCopyGeneration != expectedGeneration {
            return false
        }
        clipboard.clearContents()
        clipboard.setString(selected, forType: .string)
        clipboardCopiedFeedback?()
        return true
    }

    func selectNone() {
        clearLocalSelectionAnchors()
        driver?.select(.clear)
        selectionDidChange?(false)
    }

    var canRequestControl: Bool {
        guard let driver else { return false }
        let state = driver.state
        guard !state.isHistoryOnly, !state.canWrite, state.controlRole == .observer, !driver.isRequestingControl else {
            return false
        }
        if case .attached = state.link { return true }
        return false
    }

    private var canRequestReconnect: Bool {
        reconnectRequested != nil && (canReconnectProvider?() == true)
    }

    // MARK: - Context Menu & Main Menu Responder Actions

    @objc func contextOpenLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        browserOpener(url)
    }

    @objc func contextOpenSemanticLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let hit = item.representedObject as? SemanticLinkHit else { return }
        handleSemanticLinkActivation(hit: hit, rawLink: hit.displayString, params: [:])
    }

    @objc func contextPreviewRemoteFile(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let path = item.representedObject as? String, !path.isEmpty else { return }
        openRemoteFileInQuickLookRequested?(path)
    }

    @objc func contextOpenLocalhostDirect(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let url = item.representedObject as? URL else { return }
        if let openLocalhostDirectRequested {
            openLocalhostDirectRequested(url)
        } else {
            browserOpener(url)
        }
    }

    @objc func contextCopyLink(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let urlText = item.representedObject as? String, !urlText.isEmpty else { return }
        clipboard.clearContents()
        clipboard.setString(urlText, forType: .string)
        clipboardCopiedFeedback?()
    }

    @objc func contextCopySpecificBlockOutput(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let block = item.representedObject as? SemanticCommandBlock else { return }
        Task { @MainActor [weak self] in
            _ = await self?.copyCommandBlockOutput(block, includeCommand: false)
        }
    }

    @objc func contextCopySpecificBlockCommandAndOutput(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let block = item.representedObject as? SemanticCommandBlock else { return }
        Task { @MainActor [weak self] in
            _ = await self?.copyCommandBlockOutput(block, includeCommand: true)
        }
    }

    @objc func contextPasteDirectly(_ sender: Any?) {
        guard acceptsShellInput, let text = clipboard.string(forType: .string), !text.isEmpty else { return }
        enqueuePaste(text, mode: .directBypass)
    }

    @objc func contextClearSelection(_ sender: Any?) { selectNone() }
    @objc func contextFindInOutput(_ sender: Any?) { findInOutput() }
    @objc func contextClearScreen(_ sender: Any?) {
        if let clearRequested {
            clearRequested()
        } else {
            driver?.clearScrollback()
            if acceptsShellInput {
                driver?.send(.bytes(Data([0x0C])))
            }
        }
    }

    @objc func contextResetTerminalState(_ sender: Any?) {
        if let resetTerminalStateRequested {
            resetTerminalStateRequested()
        } else {
            resetTerminalModesPreservingHistory()
        }
    }

    @objc func contextOpenNewTab(_ sender: Any?) { newTabRequested?() }
    @objc func contextOpenNewTabInCurrentDirectory(_ sender: Any?) { newTabInCurrentDirectoryRequested?() }
    @objc func contextOpenSFTP(_ sender: Any?) { openSFTPRequested?() }

    @objc func contextToggleOptionAsMeta(_ sender: Any?) {
        if let toggleOptionAsMetaRequested { toggleOptionAsMetaRequested() }
        else { optionAsMetaKey.toggle() }
    }

    @objc func contextToggleCopyOnSelect(_ sender: Any?) {
        if let toggleCopyOnSelectRequested { toggleCopyOnSelectRequested() }
        else { copyOnSelectEnabled.toggle() }
    }

    @objc func contextToggleAllowOSC52(_ sender: Any?) {
        if let toggleAllowOSC52Requested { toggleAllowOSC52Requested() }
        else { allowOSC52ClipboardEnabled.toggle() }
    }

    @objc func contextToggleMouseReporting(_ sender: Any?) {
        if let toggleAllowMouseReportingRequested { toggleAllowMouseReportingRequested() }
        else { allowMouseReporting.toggle() }
    }

    @objc func contextToggleRightClickMouseReporting(_ sender: Any?) {
        if let toggleRightClickMouseReportingRequested { toggleRightClickMouseReportingRequested() }
        else { allowRightClickMouseReporting.toggle() }
    }

    @objc func contextToggleFontLigatures(_ sender: Any?) {
        if let toggleFontLigaturesRequested { toggleFontLigaturesRequested() }
        else { fontLigaturesEnabled.toggle() }
    }

    @objc func contextToggleVisualBell(_ sender: Any?) {
        if let toggleVisualBellRequested { toggleVisualBellRequested() }
        else { visualBellEnabled.toggle() }
    }

    @objc func contextCloseSplitPane(_ sender: Any?) { closeSplitPaneRequested?() }

    @objc func sshmonSplitRight(_ sender: Any?) { splitRightRequested?() }
    @objc func sshmonSplitDown(_ sender: Any?) { splitDownRequested?() }
    @objc func sshmonCloseSplitOrTab(_ sender: Any?) { closeTabRequested?() }
    @objc func sshmonDetachSession(_ sender: Any?) { detachSessionRequested?() }
    @objc func sshmonForgetSession(_ sender: Any?) { forgetSessionRequested?() }
    @objc func sshmonRequestControl(_ sender: Any?) {
        if let requestControlRequested {
            requestControlRequested()
        } else if let driver, canRequestControl {
            Task { @MainActor in
                _ = await driver.requestControl()
            }
        }
    }
    @objc func sshmonFocusNextPane(_ sender: Any?) { focusNextPaneRequested?() }
    @objc func sshmonFocusPreviousPane(_ sender: Any?) { focusPreviousPaneRequested?() }
    @objc func sshmonClearScrollback(_ sender: Any?) { contextClearScreen(sender) }
    @objc func sshmonZoomIn(_ sender: Any?) { fontAdjustment?(1) }
    @objc func sshmonZoomOut(_ sender: Any?) { fontAdjustment?(-1) }
    @objc func sshmonZoomReset(_ sender: Any?) { resetFontRequested?() }
    @objc func sshmonFindNext(_ sender: Any?) { findMatch(next: true) }
    @objc func sshmonFindPrevious(_ sender: Any?) { findMatch(next: false) }

    @objc func sshmonReconnectSession(_ sender: Any?) {
        if canRequestReconnect {
            reconnectRequested?()
        }
    }

    @objc func sshmonJumpPreviousPrompt(_ sender: Any?) { _ = jumpToPreviousCommandPrompt() }
    @objc func sshmonJumpNextPrompt(_ sender: Any?) { _ = jumpToNextCommandPrompt() }

    @objc func sshmonCopyLastCommandOutput(_ sender: Any?) {
        Task { @MainActor [weak self] in
            _ = await self?.copyLastCommandOutput(includeCommand: false)
        }
    }

    @objc func sshmonCopyLastCommandAndOutput(_ sender: Any?) {
        Task { @MainActor [weak self] in
            _ = await self?.copyLastCommandOutput(includeCommand: true)
        }
    }

    @objc func sshmonOpenCommandPalette(_ sender: Any?) { openCommandPaletteRequested?() }
    @objc func sshmonToggleBroadcastInput(_ sender: Any?) { toggleBroadcastInputRequested?() }
    @objc func sshmonInjectShellIntegration(_ sender: Any?) { injectShellIntegrationRequested?() }

    @objc func contextPerformConnectionAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, let action = item.representedObject as? () -> Void {
            action()
        } else {
            connectionMenuAction?()?.action()
        }
    }

    // MARK: - Menu Bar Validation (HIG: Menu Bar Disables Rather Than Hides Unavailable Commands)

    func validateTerminalUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        let blocks = cachedSemanticSnapshot?.blocks ?? []
        let hasSemanticBlocks = !blocks.isEmpty
        let hasCopyableLastCommand = Self.preferredLastCommandBlock(in: blocks) != nil
        switch item.action {
        case #selector(copy(_:)):
            return hasSelection
        case #selector(paste(_:)), #selector(contextPasteDirectly(_:)):
            return acceptsShellInput
        case #selector(selectAll(_:)),
             #selector(contextClearSelection(_:)),
             #selector(contextOpenLink(_:)),
             #selector(contextOpenSemanticLink(_:)),
             #selector(contextPreviewRemoteFile(_:)),
             #selector(contextOpenLocalhostDirect(_:)),
             #selector(contextCopyLink(_:)),
             #selector(contextCopySpecificBlockOutput(_:)),
             #selector(contextCopySpecificBlockCommandAndOutput(_:)),
             #selector(contextFindInOutput(_:)),
             #selector(contextClearScreen(_:)),
             #selector(contextResetTerminalState(_:)),
             #selector(contextToggleOptionAsMeta(_:)),
             #selector(contextToggleCopyOnSelect(_:)),
             #selector(contextToggleAllowOSC52(_:)),
             #selector(contextToggleMouseReporting(_:)),
             #selector(contextToggleRightClickMouseReporting(_:)),
             #selector(contextToggleFontLigatures(_:)),
             #selector(contextToggleVisualBell(_:)),
             #selector(contextPerformConnectionAction(_:)):
            return true
        case #selector(sshmonFindNext(_:)), #selector(sshmonFindPrevious(_:)):
            return currentSearchSummary?.status == .ready && (currentSearchSummary?.matchCount ?? 0) > 0
        case #selector(sshmonJumpPreviousPrompt(_:)):
            return !isAlternateScreen && hasSemanticBlocks
        case #selector(sshmonJumpNextPrompt(_:)):
            return !isAlternateScreen && (hasSemanticBlocks || scrollbackDistance > 0)
        case #selector(sshmonCopyLastCommandOutput(_:)), #selector(sshmonCopyLastCommandAndOutput(_:)):
            return hasCopyableLastCommand
        case #selector(sshmonInjectShellIntegration(_:)):
            return injectShellIntegrationRequested != nil && acceptsShellInput
        case #selector(sshmonOpenCommandPalette(_:)):
            return openCommandPaletteRequested != nil
        case #selector(sshmonToggleBroadcastInput(_:)):
            if let menuItem = item as? NSMenuItem {
                menuItem.state = (isBroadcastInputActiveProvider?() ?? false) ? .on : .off
            }
            return toggleBroadcastInputRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonSplitRight(_:)):
            return splitRightRequested != nil && (canSplitProvider?() ?? true)
        case #selector(sshmonSplitDown(_:)):
            return splitDownRequested != nil && (canSplitProvider?() ?? true)
        case #selector(contextCloseSplitPane(_:)):
            return closeSplitPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonCloseSplitOrTab(_:)):
            return closeTabRequested != nil
        case #selector(sshmonDetachSession(_:)):
            return detachSessionRequested != nil
        case #selector(sshmonForgetSession(_:)):
            return forgetSessionRequested != nil
        case #selector(sshmonRequestControl(_:)):
            return canRequestControl
        case #selector(sshmonFocusNextPane(_:)), #selector(sshmonFocusPreviousPane(_:)):
            return focusNextPaneRequested != nil && (hasSplitsProvider?() ?? false)
        case #selector(sshmonClearScrollback(_:)):
            return clearRequested != nil || driver != nil
        case #selector(sshmonZoomIn(_:)), #selector(sshmonZoomOut(_:)):
            return fontAdjustment != nil
        case #selector(sshmonZoomReset(_:)):
            return resetFontRequested != nil
        case #selector(sshmonReconnectSession(_:)):
            return canRequestReconnect
        case #selector(contextOpenNewTab(_:)):
            return newTabRequested != nil
        case #selector(contextOpenNewTabInCurrentDirectory(_:)):
            return newTabInCurrentDirectoryRequested != nil
        case #selector(contextOpenSFTP(_:)):
            return openSFTPRequested != nil
        default:
            return false
        }
    }
}
