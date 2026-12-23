import AppKit
import Foundation
import SSHMonCore

extension TerminalCommandPaletteController {
    func buildCatalogItems() -> [TerminalPaletteItem] {
        var items: [TerminalPaletteItem] = []
        let activeSession = context.activeSession
        let activeServerID = activeSession?.server.id

        if AirTTYConnectionPresentation.shared.presentation.needsAttentionCount > 0 {
            items.append(TerminalPaletteItem(
                id: "action.connection.review",
                category: .action,
                title: AirTTYConnectionText.string("attention.reviewWaitingHosts"),
                subtitle: AirTTYConnectionText.string("attention.waitingHosts"),
                icon: "person.crop.circle.badge.exclamationmark",
                shortcutHint: nil,
                searchKeywords: AirTTYConnectionText.string("attention.requests"),
                perform: { [weak self] _ in
                    self?.dismiss()
                    AirTTYConnectionPresentation.shared.review()
                }
            ))
        }
        appendApprovalAndTabItems(into: &items)
        appendSnippetItems(for: activeServerID, into: &items)
        appendServerAndSplitItems(activeSession: activeSession, into: &items)
        appendTerminalActionItems(activeSession: activeSession, into: &items)
        if let model = context.model {
            items.append(TerminalPaletteItem(
                id: "action.workbench.orchestration",
                category: .action,
                title: "打开编排与触发 / DAG 画布…",
                subtitle: "跨机 DAG 编排、决策门控、热交接与只读 AIOps 巡检 Bot",
                icon: "point.3.connected.trianglepath.dotted",
                shortcutHint: "⌥⌘G",
                searchKeywords: "dag orchestration handoff aiops bot gate 编排 触发 交接 巡检",
                perform: { [weak self, weak model, weak owner = context.workbench] _ in
                    self?.dismiss()
                    model?.openWorkbenchOrchestration(.dagCanvas, in: owner)
                }
            ))
            appendEcosystemActionItems(for: model, into: &items)
        }
        return items
    }

    private func appendApprovalAndTabItems(into items: inout [TerminalPaletteItem]) {
        var seenTabs = Set<UUID>()
        var candidateTabs: [SSHTerminalSession] = []

        if let model = context.model {
            for ws in model.workspaceWindows {
                for tab in ws.openTabs where seenTabs.insert(tab.id).inserted {
                    candidateTabs.append(tab)
                }
            }
            for tab in model.terminalSessions where seenTabs.insert(tab.id).inserted {
                candidateTabs.append(tab)
            }
        } else {
            for tab in context.tabs where seenTabs.insert(tab.id).inserted {
                candidateTabs.append(tab)
            }
        }

        for tab in candidateTabs {
            for pane in tab.splitContainer.panes where pane.tabActivityState == .waitingApproval {
                let serverLabel = pane.tabServerTitle
                let topic = pane.activeCommand.isEmpty ? "AI 终端等待确认" : pane.activeCommand
                items.append(
                    TerminalPaletteItem(
                        id: "approval.\(tab.id.uuidString).\(pane.id.uuidString)",
                        category: .approval,
                        title: "AI 待拍板 · \(serverLabel)",
                        subtitle: "\(topic) · \(pane.fullRemoteDirectory.isEmpty ? pane.server.host : pane.fullRemoteDirectory)",
                        icon: "hand.raised.fill",
                        shortcutHint: "点击处理",
                        isAlertTint: true,
                        searchKeywords: "approval waiting ai 待拍板 审批 确认 \(serverLabel) \(pane.server.host) \(topic) \(pane.fullRemoteDirectory)",
                        perform: { [weak self] _ in
                            guard let self else { return }
                            let model = self.context.model
                            let workbench = self.context.workbench
                            let selectTab = self.context.selectTab
                            self.dismiss()
                            if let model {
                                model.focusTerminalTarget(hostID: pane.server.id, tabID: tab.id, paneID: pane.id, in: workbench)
                            } else {
                                tab.splitContainer.focus(pane.id, makeFirstResponder: true)
                                selectTab?(tab.id)
                            }
                        }
                    )
                )
            }

            let displayPane = tab.splitContainer.displaySession
            let serverLabel = tab.tabServerTitle
            let titleText = displayPane.tabInlineContext ?? serverLabel
            let subtitleParts = [
                serverLabel,
                displayPane.tabActivitySubtitle,
                displayPane.fullRemoteDirectory
            ].filter { !$0.isEmpty }
            let splitHosts = tab.splitContainer.panes.map(\.tabServerTitle).joined(separator: " ")

            items.append(
                TerminalPaletteItem(
                    id: "tab.\(tab.id.uuidString)",
                    category: .tab,
                    title: "切换标签 · \(titleText)",
                    subtitle: subtitleParts.joined(separator: " · "),
                    icon: tab.splitContainer.anyWaitingApproval ? "hand.raised.fill" : "macwindow.on.rectangle",
                    isAlertTint: tab.splitContainer.anyWaitingApproval,
                    searchKeywords: "tab switch 标签 \(serverLabel) \(tab.server.host) \(displayPane.activeCommand) \(displayPane.fullRemoteDirectory) \(splitHosts)",
                    perform: { [weak self] _ in
                        guard let self else { return }
                        let selectTab = self.context.selectTab
                        self.dismiss()
                        selectTab?(tab.id)
                    }
                )
            )
        }
    }

    private func appendSnippetItems(for activeServerID: UUID?, into items: inout [TerminalPaletteItem]) {
        let snippets = snippetStore.snippets(for: activeServerID)
        for snippet in snippets {
            let varsHint = snippet.requiresVariableInput
                ? "参数: " + snippet.variables.map { "{{\($0.name)}}" }.joined(separator: " ")
                : nil
            let subtitleText = varsHint.map { "[\(snippet.category)] \(snippet.commandTemplate) · \($0)" }
                ?? "[\(snippet.category)] \(snippet.commandTemplate)"

            items.append(
                TerminalPaletteItem(
                    id: "snippet.\(snippet.id.uuidString)",
                    category: .snippet,
                    title: snippet.title,
                    subtitle: subtitleText,
                    icon: snippet.requiresVariableInput ? "curlybraces.square" : "terminal",
                    shortcutHint: snippet.requiresVariableInput ? "填写变量" : (snippet.autoExecute ? "⏎ 执行" : "⏎ 插入"),
                    searchKeywords: "snippet runbook 代码片段 脚本 \(snippet.category) \(snippet.commandTemplate) \(snippet.tags.joined(separator: " "))",
                    snippet: snippet,
                    perform: { [weak self] shouldExecute in
                        guard let self else { return }
                        let cmd = snippet.render()
                        self.dispatchCommandToTerminal(cmd, execute: shouldExecute)
                    }
                )
            )
        }

        items.append(
            TerminalPaletteItem(
                id: "action.snippet.create",
                category: .snippet,
                title: "新建代码片段 / Runbook…",
                subtitle: "支持 {{variable}} 与 {{variable:default}} 参数化模板，跨端同步复用",
                icon: "plus.rectangle.on.folder",
                searchKeywords: "new create add snippet runbook 新建 添加 代码片段 模板",
                perform: { [weak self] _ in
                    self?.enterCreateSnippetMode()
                }
            )
        )
    }

    private func appendServerAndSplitItems(activeSession: SSHTerminalSession?, into items: inout [TerminalPaletteItem]) {
        for server in context.availableServers {
            let name = cleanLabel(server.displayName)
            let endpoint = server.username.isEmpty ? server.host : "\(server.username)@\(server.host)"

            items.append(
                TerminalPaletteItem(
                    id: "server.open.\(server.id.uuidString)",
                    category: .server,
                    title: "打开终端 · \(name)",
                    subtitle: endpoint,
                    icon: "server.rack",
                    searchKeywords: "server ssh connect 打开 连接 服务器 \(name) \(server.host) \(server.username)",
                    perform: { [weak self] _ in
                        guard let self else { return }
                        let openServer = self.context.openServerTab
                        self.dismiss()
                        openServer?(server.id)
                    }
                )
            )

            if let model = context.model {
                items.append(
                    TerminalPaletteItem(
                        id: "server.newwin.\(server.id.uuidString)",
                        category: .server,
                        title: "在新窗口打开终端 · \(name)",
                        subtitle: endpoint,
                        icon: "macwindow.badge.plus",
                        searchKeywords: "window new server 新窗口 服务器 \(name) \(server.host)",
                        perform: { [weak self, weak model] _ in
                            self?.dismiss()
                            _ = model?.workbenchRouter.openTerminal(for: server.id, inNewWindow: true, focus: true)
                        }
                    )
                )
            }

            if let activeSession {
                let splitContainer = activeSession.owningSplitContainer ?? activeSession.splitContainer
                items.append(
                    TerminalPaletteItem(
                        id: "split.right.\(server.id.uuidString)",
                        category: .split,
                        title: "向右分屏连接 · \(name)",
                        subtitle: "在当前工作台右侧并排打开 \(endpoint)",
                        icon: "rectangle.split.2x1",
                        shortcutHint: server.id == activeSession.server.id ? "⌘D" : "跨服分屏",
                        searchKeywords: "split right horizontal Cross-Server 分屏 向右 跨服 \(name) \(server.host)",
                        perform: { [weak self, weak splitContainer, weak activeSession] _ in
                            self?.dismiss()
                            guard let splitContainer, let activeSession else { return }
                            _ = splitContainer.split(axis: .horizontal, from: activeSession.id, server: server)
                        }
                    )
                )

                items.append(
                    TerminalPaletteItem(
                        id: "split.down.\(server.id.uuidString)",
                        category: .split,
                        title: "向下分屏连接 · \(name)",
                        subtitle: "在当前工作台下方并排打开 \(endpoint)",
                        icon: "rectangle.split.1x2",
                        shortcutHint: server.id == activeSession.server.id ? "⇧⌘D" : "跨服分屏",
                        searchKeywords: "split down vertical Cross-Server 分屏 向下 跨服 \(name) \(server.host)",
                        perform: { [weak self, weak splitContainer, weak activeSession] _ in
                            self?.dismiss()
                            guard let splitContainer, let activeSession else { return }
                            _ = splitContainer.split(axis: .vertical, from: activeSession.id, server: server)
                        }
                    )
                )
            }
        }
    }

    private func appendTerminalActionItems(activeSession: SSHTerminalSession?, into items: inout [TerminalPaletteItem]) {
        if let toggleSFTP = context.toggleSFTP {
            items.append(
                TerminalPaletteItem(
                    id: "action.toggle.sftp",
                    category: .action,
                    title: "显示 / 隐藏 SFTP 文件栏",
                    subtitle: "切换当前服务器的远程文件管理与外部编辑器联动",
                    icon: "folder",
                    shortcutHint: "⇧⌘E",
                    searchKeywords: "sftp files folder 文件 传输 目录",
                    perform: { [weak self] _ in
                        self?.dismiss()
                        toggleSFTP()
                    }
                )
            )
        }

        guard let session = activeSession else { return }
        let container = session.owningSplitContainer ?? session.splitContainer

        items.append(
            TerminalPaletteItem(
                id: "action.toggle.broadcast",
                category: .action,
                title: container.isBroadcastInputEnabled ? "关闭多窗格广播输入" : "开启多窗格广播输入",
                subtitle: "将键盘输入与命令片段同步发送到当前标签的所有分屏窗格",
                icon: "dot.radiowaves.left.and.right",
                shortcutHint: "⌥⌘I",
                isAlertTint: container.isBroadcastInputEnabled,
                searchKeywords: "broadcast input multi-pane 广播 同步 输入 分屏",
                perform: { [weak self, weak container] _ in
                    self?.dismiss()
                    container?.toggleBroadcastInput()
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.prompt.prev",
                category: .action,
                title: "跳转到上一条命令提示符",
                subtitle: "基于 OSC 133 语义标记快速回溯历史命令输出",
                icon: "arrow.up.to.line",
                shortcutHint: "⇧⌘↑",
                searchKeywords: "jump previous prompt osc133 上一条 提示符 命令",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    _ = session?.terminal.jumpToPreviousCommandPrompt()
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.prompt.next",
                category: .action,
                title: "跳转到下一条命令提示符",
                subtitle: "基于 OSC 133 语义标记定位下一段命令输出",
                icon: "arrow.down.to.line",
                shortcutHint: "⇧⌘↓",
                searchKeywords: "jump next prompt osc133 下一条 提示符 命令",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    _ = session?.terminal.jumpToNextCommandPrompt()
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.copy.last.output",
                category: .action,
                title: "复制上一条命令输出",
                subtitle: "仅提取最近一条已完成命令的标准输出内容",
                icon: "doc.on.doc",
                shortcutHint: "⌥⇧⌘C",
                searchKeywords: "copy last command output 复制 命令 输出 osc133",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    Task { _ = await session?.terminal.copyLastCommandOutput(includeCommand: false) }
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.copy.last.cmd_output",
                category: .action,
                title: "复制上一条命令及输出",
                subtitle: "同时复制命令行与完整输出（适合粘贴给 AI 排障）",
                icon: "doc.on.clipboard",
                searchKeywords: "copy last command with output 复制 命令行 输出 osc133",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    Task { _ = await session?.terminal.copyLastCommandOutput(includeCommand: true) }
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.inject.shell.hook",
                category: .action,
                title: "注入零侵入 Shell 语义集成 (OSC 133 + OSC 7)",
                subtitle: "不修改远端任何配置文件，即时启用提示符跳转、退出码圆点与路径追踪",
                icon: "wand.and.stars",
                searchKeywords: "shell integration hook osc133 osc7 zsh bash fish 语义 注入",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    session?.injectShellIntegrationHook(shell: .auto)
                }
            )
        )

        if session.isObserverReadOnly {
            items.append(
                TerminalPaletteItem(
                    id: "action.session.claim_control",
                    category: .action,
                    title: "申请控制权",
                    subtitle: "从旁观只读模式接管当前终端输入控制",
                    icon: "hand.raised",
                    searchKeywords: "claim control observer 申请 控制 旁观 只读",
                    perform: { [weak self, weak session] _ in
                        self?.dismiss()
                        Task { _ = await session?.requestControl() }
                    }
                )
            )
        }

        if !session.isDemo && !session.isHistoryOnly {
            items.append(
                TerminalPaletteItem(
                    id: "action.session.detach",
                    category: .action,
                    title: "分离会话（保留后台运行）",
                    subtitle: "关闭当前界面标签并保存存档，保持后台进程继续运行",
                    icon: "rectangle.portrait.and.arrow.right",
                    searchKeywords: "detach background 分离 后台 运行",
                    perform: { [weak self, weak session] _ in
                        self?.dismiss()
                        session?.onDetachRequested?()
                    }
                )
            )
        }

        if !session.isDemo {
            items.append(
                TerminalPaletteItem(
                    id: "action.session.forget",
                    category: .action,
                    title: "忘记会话…",
                    subtitle: "清除该会话的本地历史存档（可选仅删历史或结束进程）",
                    icon: "trash",
                    searchKeywords: "forget delete history 忘记 删除 历史 存档",
                    perform: { [weak self, weak session] _ in
                        self?.dismiss()
                        session?.onForgetRequested?()
                    }
                )
            )
        }

        items.append(
            TerminalPaletteItem(
                id: "action.toggle.ligatures",
                category: .action,
                title: session.fontLigaturesEnabled ? "关闭编程字体连字 (Ligatures)" : "开启编程字体连字 (Ligatures)",
                subtitle: "支持 -> => != === 等编程符号连字渲染",
                icon: "character.textbox",
                searchKeywords: "font ligatures 连字 字体",
                perform: { [weak self, weak session] _ in
                    self?.dismiss()
                    session?.toggleFontLigatures()
                }
            )
        )

        for mode in TerminalPersistentSessionMode.allCases {
            let isCurrent = session.persistentSessionMode == mode
            items.append(
                TerminalPaletteItem(
                    id: "action.persist.\(mode.rawValue)",
                    category: .action,
                    title: "持久化远端会话 · \(mode.title)" + (isCurrent ? "（当前）" : ""),
                    subtitle: "SSH 断线重连后自动恢复原终端会话，避免 SIGHUP 中断任务",
                    icon: "arrow.triangle.2.circlepath.circle",
                    searchKeywords: "persistent session tmux zellij keepalive 持久化 断线重连 \(mode.rawValue)",
                    perform: { [weak self, weak session] _ in
                        self?.dismiss()
                        session?.selectPersistentSessionMode(mode)
                    }
                )
            )
        }
        if let model = context.model {
            items.append(
                TerminalPaletteItem(
                    id: "action.bot.new", category: .action,
                    title: "新建 Bot 并派发任务", subtitle: "创建跨机智能 Bot 并用一句话下发任务",
                    icon: "sparkles", shortcutHint: "⇧⌘B",
                    searchKeywords: "bot new agent ai autopilot 新建 智能 派发 任务",
                    perform: { [weak self, weak model, weak owner = context.workbench] _ in
                        self?.dismiss()
                        model?.workbenchRouter.openCreateBotSheet(in: owner)
                    }
                )
            )
            items.append(
                TerminalPaletteItem(
                    id: "action.orchestration.dag", category: .action,
                    title: "打开 DAG 步骤图与编排画布…", subtitle: "查看多步骤执行图与触发条件",
                    icon: "point.3.connected.trianglepath.dotted", shortcutHint: "⌥⌘G",
                    searchKeywords: "dag orchestration graph workflow 编排 步骤图 触发",
                    perform: { [weak self, weak model, weak owner = context.workbench] _ in
                        self?.dismiss()
                        model?.openWorkbenchOrchestration(.dagCanvas, in: owner)
                    }
                )
            )
        }
    }
}
