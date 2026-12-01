import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Smooth Scroll, Mouse & Context Menu

    func handleScrollWheel(with event: NSEvent, superScrollWheel: (NSEvent) -> Void) {
        let term = getTerminal()
        // Only forward wheel steps as VT/SGR mouse wheel events inside alternate screen
        // (e.g. tmux, vim, full-screen OpenCode/Codex TUI) unless Option is held to bypass.
        // In normal screen (`!isAlternateScreen`), always scroll terminal history so normal-screen
        // AI CLIs or stale `mouseMode` flags never hijack trackpad history scrolling or echo raw SGR garbage.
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
            let began = event.phase == .began || event.momentumPhase == .began
            let ended = event.phase == .ended || event.phase == .cancelled
                || event.momentumPhase == .ended || event.momentumPhase == .cancelled
            smoothScroll(
                pixelDeltaY: event.scrollingDeltaY,
                began: began,
                ended: ended
            )
            showScrollIndicator()
            fadeScrollIndicator()
            notifyViewport()
            return
        }
        let lines = scrollAccumulator.consume(
            delta: event.scrollingDeltaY,
            precise: false,
            rowHeight: Double(rowHeight),
            began: event.phase == .began
        )
        if lines > 0 { scrollUp(lines: lines) }
        else if lines < 0 { scrollDown(lines: -lines) }
        showScrollIndicator(); fadeScrollIndicator()
        notifyViewport()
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

        if bounds.width > 0 && bounds.height > 0,
           let rawLink = linkText(at: event),
           let validURL = Self.validatedWebURL(rawLink) {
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

            menu.addItem(.separator())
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

        menu.addItem(.separator())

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
                let splitRightItem = NSMenuItem(
                    title: tr("向右分屏 (⌘D)"),
                    action: #selector(sshmonSplitRight(_:)),
                    keyEquivalent: ""
                )
                splitRightItem.target = self
                splitRightItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitRightItem)
            }
            if splitDownRequested != nil {
                let splitDownItem = NSMenuItem(
                    title: tr("向下分屏 (⌘⇧D)"),
                    action: #selector(sshmonSplitDown(_:)),
                    keyEquivalent: ""
                )
                splitDownItem.target = self
                splitDownItem.isEnabled = canSplitProvider?() ?? true
                menu.addItem(splitDownItem)
            }
            if isCurrentlySplit, closeSplitPaneRequested != nil {
                let closeSplitItem = NSMenuItem(
                    title: tr("关闭当前分屏"),
                    action: #selector(contextCloseSplitPane(_:)),
                    keyEquivalent: ""
                )
                closeSplitItem.target = self
                closeSplitItem.isEnabled = true
                menu.addItem(closeSplitItem)
            }
            if newTabInCurrentDirectoryRequested != nil {
                let newTabInDirItem = NSMenuItem(
                    title: tr("在当前路径新开标签页"),
                    action: #selector(contextOpenNewTabInCurrentDirectory(_:)),
                    keyEquivalent: ""
                )
                newTabInDirItem.target = self
                newTabInDirItem.isEnabled = true
                menu.addItem(newTabInDirItem)
            }
            if newTabRequested != nil {
                let newTabItem = NSMenuItem(
                    title: tr("新建同主机标签页"),
                    action: #selector(contextOpenNewTab(_:)),
                    keyEquivalent: "t"
                )
                newTabItem.target = self
                newTabItem.isEnabled = true
                menu.addItem(newTabItem)
            }
            if openSFTPRequested != nil {
                let sftpItem = NSMenuItem(
                    title: tr("打开 SFTP 文件管理"),
                    action: #selector(contextOpenSFTP(_:)),
                    keyEquivalent: ""
                )
                sftpItem.target = self
                sftpItem.isEnabled = true
                menu.addItem(sftpItem)
            }
        }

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
                    let upgradeItem = NSMenuItem(
                        title: AppLanguageStore.shared.tr("升级直连"),
                        action: #selector(contextUpgradePeerDirect(_:)),
                        keyEquivalent: ""
                    )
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

        return menu
    }

    nonisolated static func isAllowedLink(_ link: String) -> Bool {
        validatedWebURL(link) != nil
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
