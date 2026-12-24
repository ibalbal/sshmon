import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Context Menu (HIG context-menus.md Aligned, Zero Metal Toggle)

    func buildContextMenu(for event: NSEvent) -> NSMenu? {
        if shouldForwardRightClickToRemote(with: event) { return nil }
        let tr: (String) -> String = { AppLanguageStore.shared.tr($0) }
        let menu = NSMenu(title: tr("终端"))
        menu.autoenablesItems = false

        let canCopySelection = hasSelection
        let clipboardText = clipboard.string(forType: .string) ?? ""
        let hasClipboardText = !clipboardText.isEmpty

        if let hit = resolveSemanticLinkHit(at: event) {
            appendSemanticLinkMenuItems(for: hit, into: menu, tr: tr)
        }

        // macOS HIG exception (`context-menus.md`): Copy and Paste stay visible even when disabled.
        menu.addItem(makeContextMenuItem(tr("复制"), action: #selector(copy(_:)), enabled: canCopySelection))
        menu.addItem(makeContextMenuItem(tr("粘贴"), action: #selector(paste(_:)), enabled: acceptsShellInput && hasClipboardText))

        let hasMultilineOrBreakout = clipboardText.contains("\n") || clipboardText.contains("\r")
            || clipboardText.contains("\u{1b}[201~") || clipboardText.contains("\u{009b}201~")
        if acceptsShellInput && hasClipboardText && hasMultilineOrBreakout {
            menu.addItem(makeContextMenuItem(tr("直接粘贴（跳过多行确认）"), action: #selector(contextPasteDirectly(_:))))
        }

        menu.addItem(makeContextMenuItem(tr("全选"), action: #selector(selectAll(_:))))
        if canCopySelection {
            menu.addItem(makeContextMenuItem(tr("清除选区"), action: #selector(contextClearSelection(_:))))
        }

        appendSemanticCommandMenuItems(for: event, into: menu, tr: tr)
        appendWorkspaceAndLifecycleMenuItems(into: menu, tr: tr)
        appendPreferenceAndConnectionMenuItems(into: menu, tr: tr)
        return menu
    }

    private func makeContextMenuItem(
        _ title: String,
        action: Selector,
        enabled: Bool = true,
        state: NSControl.StateValue = .off,
        representedObject: Any? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        item.state = state
        item.representedObject = representedObject
        return item
    }

    private func appendSemanticLinkMenuItems(for hit: SemanticLinkHit, into menu: NSMenu, tr: (String) -> String) {
        switch hit {
        case .web(let validURL):
            menu.addItem(makeContextMenuItem(tr("打开链接"), action: #selector(contextOpenLink(_:)), representedObject: validURL))
            menu.addItem(makeContextMenuItem(tr("复制链接地址"), action: #selector(contextCopyLink(_:)), representedObject: validURL.absoluteString))
        case .localhost(let url, let port):
            if openLocalhostDirectRequested != nil {
                menu.addItem(makeContextMenuItem(
                    AppLanguageStore.shared.trFormat("一键端口转发并在浏览器打开 (:%lld)", port),
                    action: #selector(contextOpenSemanticLink(_:)),
                    representedObject: hit
                ))
            }
            menu.addItem(makeContextMenuItem(tr("直接在本机打开链接"), action: #selector(contextOpenLocalhostDirect(_:)), representedObject: url))
            menu.addItem(makeContextMenuItem(tr("复制链接地址"), action: #selector(contextCopyLink(_:)), representedObject: url.absoluteString))
        case .file(let path, let line, _):
            if openRemoteFileInQuickLookRequested != nil {
                let editTitle = line.map { AppLanguageStore.shared.trFormat("在本地编辑器打开远程文件 (:%lld)", $0) }
                    ?? tr("在本地编辑器打开远程文件")
                menu.addItem(makeContextMenuItem(editTitle, action: #selector(contextOpenSemanticLink(_:)), representedObject: hit))
                menu.addItem(makeContextMenuItem(tr("快速预览远程文件"), action: #selector(contextPreviewRemoteFile(_:)), representedObject: path))
                menu.addItem(makeContextMenuItem(tr("复制远程文件路径"), action: #selector(contextCopyLink(_:)), representedObject: path))
            } else {
                let expanded = (path as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    let openTitle = line.map { AppLanguageStore.shared.trFormat("打开文件 (:%lld)", $0) } ?? tr("打开文件")
                    menu.addItem(makeContextMenuItem(openTitle, action: #selector(contextOpenSemanticLink(_:)), representedObject: hit))
                }
                menu.addItem(makeContextMenuItem(tr("复制路径"), action: #selector(contextCopyLink(_:)), representedObject: path))
            }
        }
        menu.addItem(.separator())
    }

    private func appendSemanticCommandMenuItems(for event: NSEvent, into menu: NSMenu, tr: (String) -> String) {
        guard !isAlternateScreen else { return }
        let blocks = cachedSemanticSnapshot?.blocks ?? []
        let hasBlocks = !blocks.isEmpty
        let hasCopyableLastCommand = Self.preferredLastCommandBlock(in: blocks) != nil
        let hovered = semanticCommandBlock(at: event)
        let showInject = injectShellIntegrationRequested != nil && acceptsShellInput
        guard hovered != nil || hasBlocks || scrollbackDistance > 0 || showInject else { return }

        menu.addItem(.separator())
        if let hovered {
            menu.addItem(makeContextMenuItem(tr("复制此命令输出"), action: #selector(contextCopySpecificBlockOutput(_:)), representedObject: hovered))
            menu.addItem(makeContextMenuItem(tr("复制此命令及输出"), action: #selector(contextCopySpecificBlockCommandAndOutput(_:)), representedObject: hovered))
        }
        if hasCopyableLastCommand {
            menu.addItem(makeContextMenuItem(tr("复制上一条命令输出"), action: #selector(sshmonCopyLastCommandOutput(_:))))
            menu.addItem(makeContextMenuItem(tr("复制上一条命令及输出"), action: #selector(sshmonCopyLastCommandAndOutput(_:))))
        }
        if hasBlocks {
            menu.addItem(makeContextMenuItem(tr("跳转到上一条命令提示符"), action: #selector(sshmonJumpPreviousPrompt(_:))))
        }
        if hasBlocks || scrollbackDistance > 0 {
            menu.addItem(makeContextMenuItem(tr("跳转到下一条命令提示符"), action: #selector(sshmonJumpNextPrompt(_:))))
        }
        if showInject {
            menu.addItem(makeContextMenuItem(tr("注入 Shell 语义集成钩子"), action: #selector(sshmonInjectShellIntegration(_:))))
        }
    }

    private func appendWorkspaceAndLifecycleMenuItems(into menu: NSMenu, tr: (String) -> String) {
        menu.addItem(.separator())
        if openCommandPaletteRequested != nil {
            menu.addItem(makeContextMenuItem(tr("命令面板与代码片段…"), action: #selector(sshmonOpenCommandPalette(_:))))
        }
        menu.addItem(makeContextMenuItem(tr("查找输出…"), action: #selector(contextFindInOutput(_:))))
        menu.addItem(makeContextMenuItem(tr("清屏"), action: #selector(contextClearScreen(_:))))
        menu.addItem(makeContextMenuItem(tr("重置终端状态"), action: #selector(contextResetTerminalState(_:))))

        let canSplit = canSplitProvider?() ?? true
        let isSplit = hasSplitsProvider?() ?? false
        let showSplits = (splitRightRequested != nil && canSplit) || (splitDownRequested != nil && canSplit) || isSplit
        if showSplits || newTabInCurrentDirectoryRequested != nil || newTabRequested != nil || openSFTPRequested != nil {
            menu.addItem(.separator())
            if splitRightRequested != nil && canSplit {
                menu.addItem(makeContextMenuItem(tr("向右分屏"), action: #selector(sshmonSplitRight(_:))))
            }
            if splitDownRequested != nil && canSplit {
                menu.addItem(makeContextMenuItem(tr("向下分屏"), action: #selector(sshmonSplitDown(_:))))
            }
            if isSplit && toggleBroadcastInputRequested != nil {
                let state: NSControl.StateValue = (isBroadcastInputActiveProvider?() ?? false) ? .on : .off
                menu.addItem(makeContextMenuItem(tr("广播输入到所有分屏"), action: #selector(sshmonToggleBroadcastInput(_:)), state: state))
            }
            if isSplit && closeSplitPaneRequested != nil {
                menu.addItem(makeContextMenuItem(tr("关闭当前分屏"), action: #selector(contextCloseSplitPane(_:))))
            }
            if newTabInCurrentDirectoryRequested != nil {
                menu.addItem(makeContextMenuItem(tr("在当前路径新开标签页"), action: #selector(contextOpenNewTabInCurrentDirectory(_:))))
            }
            if newTabRequested != nil {
                menu.addItem(makeContextMenuItem(tr("新建同主机标签页"), action: #selector(contextOpenNewTab(_:))))
            }
            if openSFTPRequested != nil {
                menu.addItem(makeContextMenuItem(tr("打开 SFTP 文件管理"), action: #selector(contextOpenSFTP(_:))))
            }
        }
    }

    private func appendPreferenceAndConnectionMenuItems(into menu: NSMenu, tr: (String) -> String) {
        menu.addItem(.separator())
        menu.addItem(makeContextMenuItem(tr("划选松手自动复制"), action: #selector(contextToggleCopyOnSelect(_:)), state: copyOnSelectEnabled ? .on : .off))
        menu.addItem(makeContextMenuItem(tr("允许远程写入剪贴板 (OSC 52)"), action: #selector(contextToggleAllowOSC52(_:)), state: allowOSC52ClipboardEnabled ? .on : .off))
        menu.addItem(makeContextMenuItem(tr("向远程上报鼠标事件"), action: #selector(contextToggleMouseReporting(_:)), state: allowMouseReporting ? .on : .off))
        menu.addItem(makeContextMenuItem(tr("右键透传给远程应用"), action: #selector(contextToggleRightClickMouseReporting(_:)), state: allowRightClickMouseReporting ? .on : .off))
        menu.addItem(makeContextMenuItem(tr("将 Option 作为 Meta 键"), action: #selector(contextToggleOptionAsMeta(_:)), state: optionAsMetaKey ? .on : .off))
        menu.addItem(makeContextMenuItem(tr("编程字体连字"), action: #selector(contextToggleFontLigatures(_:)), state: fontLigaturesEnabled ? .on : .off))

        let showControl = canRequestControl
        let commands = sessionCommands()
        let linkSummary = linkStatusSummaryProvider?()
        let connectionItem = connectionMenuAction?()
        if showControl || !commands.isEmpty || linkSummary != nil || connectionItem != nil {
            menu.addItem(.separator())
            if let linkSummary {
                let statusItem = NSMenuItem(title: linkSummary.summary, action: nil, keyEquivalent: "")
                statusItem.isEnabled = false
                menu.addItem(statusItem)
            }
            if showControl {
                menu.addItem(makeContextMenuItem(tr("申请控制权"), action: #selector(sshmonRequestControl(_:))))
            }
            for command in commands { menu.addItem(command.item()) }
            if let connectionItem {
                menu.addItem(makeContextMenuItem(connectionItem.title, action: #selector(contextPerformConnectionAction(_:)), representedObject: connectionItem.action))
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
