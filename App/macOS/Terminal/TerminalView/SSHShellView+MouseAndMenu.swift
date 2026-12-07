import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Smooth Scroll, Mouse & Context Menu

    func handleScrollWheel(with event: NSEvent, superScrollWheel: (NSEvent) -> Void) {
        let term = getTerminal()
        if isAlternateScreen {
            if allowMouseReporting && term.mouseMode != .off && !event.modifierFlags.contains(.option) {
                let lines = scrollAccumulator.consume(
                    delta: event.scrollingDeltaY,
                    precise: event.hasPreciseScrollingDeltas,
                    rowHeight: Double(rowHeight),
                    began: event.phase == .began
                )
                _ = sendMouseWheel(lines: lines, with: event)
                return
            }
            superScrollWheel(event)
            return
        }
        if event.hasPreciseScrollingDeltas {
            let beforeYDisp = term.getTopVisibleRow()
            let beforeSubOffset = subRowPixelOffset
            let began = event.phase == .began || event.momentumPhase == .began
            let ended = event.phase == .ended || event.phase == .cancelled
                || event.momentumPhase == .ended || event.momentumPhase == .cancelled
            smoothScroll(pixelDeltaY: event.scrollingDeltaY, began: began, ended: ended)
            showScrollIndicator()
            fadeScrollIndicator()
            // `smoothScroll` already invokes `scrolled(source:position:)`, which refreshes the gutter
            // and notifies the viewport outside DEC 2026 sync mode. Only refresh here if skipped.
            let moved = term.getTopVisibleRow() != beforeYDisp || abs(subRowPixelOffset - beforeSubOffset) > 1e-4
            if moved && (term.isSynchronizedOutputActive || terminalDelegate !== self) {
                (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
                notifyViewport()
            }
            return
        }
        let lines = scrollAccumulator.consume(
            delta: event.scrollingDeltaY,
            precise: false,
            rowHeight: Double(rowHeight),
            began: event.phase == .began
        )
        let beforeYDisp = term.getTopVisibleRow()
        let beforeSubOffset = subRowPixelOffset
        if lines > 0 { scrollUp(lines: lines) }
        else if lines < 0 { scrollDown(lines: -lines) }
        showScrollIndicator()
        fadeScrollIndicator()
        let moved = term.getTopVisibleRow() != beforeYDisp || abs(subRowPixelOffset - beforeSubOffset) > 1e-4
        if moved && (term.isSynchronizedOutputActive || terminalDelegate !== self) {
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            notifyViewport()
        }
    }

    func shouldForwardRightClickToRemote(with event: NSEvent) -> Bool {
        allowRightClickMouseReporting
            && isAlternateScreen
            && allowMouseReporting
            && getTerminal().mouseMode != .off
            && !event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.option)
    }

    func handleMouseDown(with event: NSEvent, superMouseDown: (NSEvent) -> Void) {
        didBecomeFirstResponder?()
        let mods = event.modifierFlags.intersection([.control, .option, .command])
        if mods == [.control] && !shouldForwardRightClickToRemote(with: event) {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
                return
            }
        }
        superMouseDown(event)
    }

    func handleRightMouseDown(with event: NSEvent, superRightMouseDown: (NSEvent) -> Void) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        didBecomeFirstResponder?()
        if shouldForwardRightClickToRemote(with: event) {
            superRightMouseDown(event)
            return
        }
        if let contextMenu = menu(for: event) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            return
        }
        superRightMouseDown(event)
    }

    func buildContextMenu(for event: NSEvent) -> NSMenu? {
        if shouldForwardRightClickToRemote(with: event) {
            return nil
        }
        let tr: (String) -> String = { AppLanguageStore.shared.tr($0) }
        let menu = NSMenu(title: tr("终端"))
        menu.autoenablesItems = false

        let selectedText = hasSelection ? (getSelection() ?? "") : ""
        let canCopySelection = !selectedText.isEmpty
        let clipboardText = clipboard.string(forType: .string) ?? ""
        let hasClipboardText = !clipboardText.isEmpty

        if let hit = resolveSemanticLinkHit(at: event) {
            appendSemanticLinkMenuItems(for: hit, into: menu, tr: tr)
        }

        let copyItem = NSMenuItem(title: tr("复制"), action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = canCopySelection
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: tr("粘贴"), action: #selector(paste(_:)), keyEquivalent: "v")
        pasteItem.target = self
        pasteItem.isEnabled = acceptsShellInput && hasClipboardText
        menu.addItem(pasteItem)

        let clipboardHasMultilineOrEscape = clipboardText.contains("\n")
            || clipboardText.contains("\r")
            || clipboardText.contains("\u{1b}[201~")
            || clipboardText.contains("\u{009b}201~")
        if acceptsShellInput && hasClipboardText && clipboardHasMultilineOrEscape {
            let directPasteItem = NSMenuItem(title: tr("直接粘贴（跳过多行确认）"), action: #selector(contextPasteDirectly(_:)), keyEquivalent: "")
            directPasteItem.target = self
            directPasteItem.isEnabled = true
            menu.addItem(directPasteItem)
        }

        let selectAllItem = NSMenuItem(title: tr("全选"), action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        selectAllItem.isEnabled = true
        menu.addItem(selectAllItem)

        if canCopySelection {
            let clearSelectionItem = NSMenuItem(title: tr("清除选区"), action: #selector(contextClearSelection(_:)), keyEquivalent: "")
            clearSelectionItem.target = self
            clearSelectionItem.isEnabled = true
            menu.addItem(clearSelectionItem)
        }

        appendSemanticCommandMenuItems(for: event, into: menu, tr: tr)

        menu.addItem(.separator())

        if openCommandPaletteRequested != nil {
            let paletteItem = NSMenuItem(title: tr("命令面板与代码片段… (⇧⌘P)"), action: #selector(sshmonOpenCommandPalette(_:)), keyEquivalent: "")
            paletteItem.target = self
            paletteItem.isEnabled = true
            menu.addItem(paletteItem)
        }

        let findItem = NSMenuItem(title: tr("查找输出…"), action: #selector(contextFindInOutput(_:)), keyEquivalent: "f")
        findItem.target = self
        findItem.isEnabled = true
        menu.addItem(findItem)

        let clearItem = NSMenuItem(title: tr("清屏"), action: #selector(contextClearScreen(_:)), keyEquivalent: "k")
        clearItem.target = self
        clearItem.isEnabled = true
        menu.addItem(clearItem)

        let resetItem = NSMenuItem(title: tr("重置终端状态（修复卡死/鼠标乱码）"), action: #selector(contextResetTerminalState(_:)), keyEquivalent: "")
        resetItem.target = self
        resetItem.isEnabled = true
        menu.addItem(resetItem)

        let hasSplitActions = splitRightRequested != nil || splitDownRequested != nil
        let isCurrentlySplit = hasSplitsProvider?() ?? false
        if hasSplitActions || newTabInCurrentDirectoryRequested != nil || newTabRequested != nil || openSFTPRequested != nil {
            menu.addItem(.separator())
            if splitRightRequested != nil {
                let splitRightItem = NSMenuItem(title: tr("向右分屏 (⌘D)"), action: #selector(sshmonSplitRight(_:)), keyEquivalent: "")
                splitRightItem.target = self
                splitRightItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitRightItem)
            }
            if splitDownRequested != nil {
                let splitDownItem = NSMenuItem(title: tr("向下分屏 (⌘⇧D)"), action: #selector(sshmonSplitDown(_:)), keyEquivalent: "")
                splitDownItem.target = self
                splitDownItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitDownItem)
            }
            if isCurrentlySplit, toggleBroadcastInputRequested != nil {
                let broadcastItem = NSMenuItem(title: tr("广播输入到所有分屏 (⌥⌘I)"), action: #selector(sshmonToggleBroadcastInput(_:)), keyEquivalent: "")
                broadcastItem.target = self
                broadcastItem.state = (isBroadcastInputActiveProvider?() ?? false) ? .on : .off
                broadcastItem.isEnabled = true
                menu.addItem(broadcastItem)
            }
            if isCurrentlySplit, closeSplitPaneRequested != nil {
                let closeSplitItem = NSMenuItem(title: tr("关闭当前分屏"), action: #selector(contextCloseSplitPane(_:)), keyEquivalent: "")
                closeSplitItem.target = self
                closeSplitItem.isEnabled = true
                menu.addItem(closeSplitItem)
            }
            if newTabInCurrentDirectoryRequested != nil {
                let newTabInDirItem = NSMenuItem(title: tr("在当前路径新开标签页"), action: #selector(contextOpenNewTabInCurrentDirectory(_:)), keyEquivalent: "")
                newTabInDirItem.target = self
                newTabInDirItem.isEnabled = true
                menu.addItem(newTabInDirItem)
            }
            if newTabRequested != nil {
                let newTabItem = NSMenuItem(title: tr("新建同主机标签页"), action: #selector(contextOpenNewTab(_:)), keyEquivalent: "t")
                newTabItem.target = self
                newTabItem.isEnabled = true
                menu.addItem(newTabItem)
            }
            if openSFTPRequested != nil {
                let sftpItem = NSMenuItem(title: tr("打开 SFTP 文件管理"), action: #selector(contextOpenSFTP(_:)), keyEquivalent: "")
                sftpItem.target = self
                sftpItem.isEnabled = true
                menu.addItem(sftpItem)
            }
        }

        appendPreferenceAndConnectionMenuItems(into: menu, tr: tr)
        return menu
    }

    private func appendSemanticLinkMenuItems(for hit: SemanticLinkHit, into menu: NSMenu, tr: (String) -> String) {
        switch hit {
        case .web(let validURL):
            let openLinkItem = NSMenuItem(title: tr("打开链接"), action: #selector(contextOpenLink(_:)), keyEquivalent: "")
            openLinkItem.target = self
            openLinkItem.representedObject = validURL
            openLinkItem.isEnabled = true
            menu.addItem(openLinkItem)

            let copyLinkItem = NSMenuItem(title: tr("复制链接地址"), action: #selector(contextCopyLink(_:)), keyEquivalent: "")
            copyLinkItem.target = self
            copyLinkItem.representedObject = validURL.absoluteString
            copyLinkItem.isEnabled = true
            menu.addItem(copyLinkItem)

        case .localhost(let url, let port):
            let forwardItem = NSMenuItem(
                title: AppLanguageStore.shared.trFormat("一键端口转发并在浏览器打开 (:%lld)", port),
                action: #selector(contextOpenSemanticLink(_:)),
                keyEquivalent: ""
            )
            forwardItem.target = self
            forwardItem.representedObject = hit
            forwardItem.isEnabled = true
            menu.addItem(forwardItem)

            let directItem = NSMenuItem(title: tr("直接在本机打开链接"), action: #selector(contextOpenLocalhostDirect(_:)), keyEquivalent: "")
            directItem.target = self
            directItem.representedObject = url
            directItem.isEnabled = true
            menu.addItem(directItem)

            let copyLinkItem = NSMenuItem(title: tr("复制链接地址"), action: #selector(contextCopyLink(_:)), keyEquivalent: "")
            copyLinkItem.target = self
            copyLinkItem.representedObject = url.absoluteString
            copyLinkItem.isEnabled = true
            menu.addItem(copyLinkItem)

        case .file(let path, let line, _):
            let editTitle = line.map { AppLanguageStore.shared.trFormat("在本地编辑器打开远程文件 (:%lld)", $0) }
                ?? tr("在本地编辑器打开远程文件")
            let openEditItem = NSMenuItem(title: editTitle, action: #selector(contextOpenSemanticLink(_:)), keyEquivalent: "")
            openEditItem.target = self
            openEditItem.representedObject = hit
            openEditItem.isEnabled = true
            menu.addItem(openEditItem)

            if openRemoteFileInQuickLookRequested != nil {
                let previewItem = NSMenuItem(title: tr("快速预览远程文件 (QuickLook)"), action: #selector(contextPreviewRemoteFile(_:)), keyEquivalent: "")
                previewItem.target = self
                previewItem.representedObject = path
                previewItem.isEnabled = true
                menu.addItem(previewItem)
            }

            let copyPathItem = NSMenuItem(title: tr("复制远程文件路径"), action: #selector(contextCopyLink(_:)), keyEquivalent: "")
            copyPathItem.target = self
            copyPathItem.representedObject = path
            copyPathItem.isEnabled = true
            menu.addItem(copyPathItem)
        }
        menu.addItem(.separator())
    }

    private func appendSemanticCommandMenuItems(for event: NSEvent, into menu: NSMenu, tr: (String) -> String) {
        let blocks = getTerminal().semanticCommandBlocks
        guard !isAlternateScreen else { return }
        menu.addItem(.separator())

        if let hoveredBlock = semanticCommandBlock(at: event) {
            let copyBlockOut = NSMenuItem(title: tr("复制此命令输出"), action: #selector(contextCopySpecificBlockOutput(_:)), keyEquivalent: "")
            copyBlockOut.target = self
            copyBlockOut.representedObject = hoveredBlock
            copyBlockOut.isEnabled = true
            menu.addItem(copyBlockOut)

            let copyBlockFull = NSMenuItem(title: tr("复制此命令及输出"), action: #selector(contextCopySpecificBlockCommandAndOutput(_:)), keyEquivalent: "")
            copyBlockFull.target = self
            copyBlockFull.representedObject = hoveredBlock
            copyBlockFull.isEnabled = true
            menu.addItem(copyBlockFull)
        }

        let hasBlocks = !blocks.isEmpty
        let copyLastOut = NSMenuItem(title: tr("复制上一条命令输出 (⌥⇧⌘C)"), action: #selector(sshmonCopyLastCommandOutput(_:)), keyEquivalent: "")
        copyLastOut.target = self
        copyLastOut.isEnabled = hasBlocks
        menu.addItem(copyLastOut)

        let copyLastFull = NSMenuItem(title: tr("复制上一条命令及输出"), action: #selector(sshmonCopyLastCommandAndOutput(_:)), keyEquivalent: "")
        copyLastFull.target = self
        copyLastFull.isEnabled = hasBlocks
        menu.addItem(copyLastFull)

        let prevPrompt = NSMenuItem(title: tr("跳转到上一条命令提示符 (⇧⌘↑)"), action: #selector(sshmonJumpPreviousPrompt(_:)), keyEquivalent: "")
        prevPrompt.target = self
        prevPrompt.isEnabled = hasBlocks
        menu.addItem(prevPrompt)

        let nextPrompt = NSMenuItem(title: tr("跳转到下一条命令提示符 (⇧⌘↓)"), action: #selector(sshmonJumpNextPrompt(_:)), keyEquivalent: "")
        nextPrompt.target = self
        nextPrompt.isEnabled = hasBlocks || scrollbackDistance > 0
        menu.addItem(nextPrompt)

        if injectShellIntegrationRequested != nil {
            let injectItem = NSMenuItem(title: tr("注入 Shell 语义集成钩子 (OSC 133 + OSC 7)"), action: #selector(sshmonInjectShellIntegration(_:)), keyEquivalent: "")
            injectItem.target = self
            injectItem.isEnabled = acceptsShellInput
            menu.addItem(injectItem)
        }
    }

    private func appendPreferenceAndConnectionMenuItems(into menu: NSMenu, tr: (String) -> String) {
        menu.addItem(.separator())

        let copyOnSelectItem = NSMenuItem(title: tr("划选松手自动复制"), action: #selector(contextToggleCopyOnSelect(_:)), keyEquivalent: "")
        copyOnSelectItem.target = self
        copyOnSelectItem.state = copyOnSelectEnabled ? .on : .off
        copyOnSelectItem.isEnabled = true
        menu.addItem(copyOnSelectItem)

        let osc52Item = NSMenuItem(title: tr("允许远程写入剪贴板 (OSC 52)"), action: #selector(contextToggleAllowOSC52(_:)), keyEquivalent: "")
        osc52Item.target = self
        osc52Item.state = allowOSC52ClipboardEnabled ? .on : .off
        osc52Item.isEnabled = true
        menu.addItem(osc52Item)

        let mouseReportingItem = NSMenuItem(title: tr("向远程上报鼠标事件（关闭可在 tmux/vim 直接划选）"), action: #selector(contextToggleMouseReporting(_:)), keyEquivalent: "")
        mouseReportingItem.target = self
        mouseReportingItem.state = allowMouseReporting ? .on : .off
        mouseReportingItem.isEnabled = true
        menu.addItem(mouseReportingItem)

        let rightClickMouseItem = NSMenuItem(title: tr("右键透传给远程应用（Shift+右键仍弹菜单）"), action: #selector(contextToggleRightClickMouseReporting(_:)), keyEquivalent: "")
        rightClickMouseItem.target = self
        rightClickMouseItem.state = allowRightClickMouseReporting ? .on : .off
        rightClickMouseItem.isEnabled = true
        menu.addItem(rightClickMouseItem)

        let optionMetaItem = NSMenuItem(title: tr("将 Option 作为 Meta 键"), action: #selector(contextToggleOptionAsMeta(_:)), keyEquivalent: "")
        optionMetaItem.target = self
        optionMetaItem.state = optionAsMetaKey ? .on : .off
        optionMetaItem.isEnabled = true
        menu.addItem(optionMetaItem)

        let ligaturesItem = NSMenuItem(title: tr("编程字体连字 (Ligatures)"), action: #selector(contextToggleFontLigatures(_:)), keyEquivalent: "")
        ligaturesItem.target = self
        ligaturesItem.state = fontLigaturesEnabled ? .on : .off
        ligaturesItem.isEnabled = true
        menu.addItem(ligaturesItem)

        let metalItem = NSMenuItem(title: tr("GPU 硬件加速渲染 (Metal)"), action: #selector(contextToggleMetalRenderer(_:)), keyEquivalent: "")
        metalItem.target = self
        metalItem.state = metalRendererEnabled ? .on : .off
        metalItem.isEnabled = true
        menu.addItem(metalItem)

        let linkSummary = linkStatusSummaryProvider?()
        let connectionItem = connectionMenuAction?()
        if linkSummary != nil || connectionItem != nil {
            menu.addItem(.separator())
            if let linkSummary {
                let statusItem = NSMenuItem(title: linkSummary.summary, action: nil, keyEquivalent: "")
                statusItem.isEnabled = false
                menu.addItem(statusItem)
                if linkSummary.isRelay, upgradePeerDirectRequested != nil {
                    let upgradeItem = NSMenuItem(title: tr("升级直连"), action: #selector(contextUpgradePeerDirect(_:)), keyEquivalent: "")
                    upgradeItem.target = self
                    upgradeItem.isEnabled = true
                    menu.addItem(upgradeItem)
                }
            }
            if let connectionItem {
                let sshItem = NSMenuItem(title: connectionItem.title, action: #selector(contextPerformConnectionAction(_:)), keyEquivalent: "")
                sshItem.target = self
                sshItem.representedObject = connectionItem.action
                sshItem.isEnabled = true
                menu.addItem(sshItem)
            }
        }
    }

    nonisolated static func isAllowedLink(_ link: String) -> Bool {
        validatedWebURL(link) != nil
    }

    nonisolated static func classifySemanticLink(_ link: String, currentDirectory: String? = nil) -> SemanticLinkHit? {
        SemanticLinkHit.classify(link, currentDirectory: currentDirectory)
    }

    nonisolated static func validatedWebURL(_ link: String) -> URL? {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }
}
