import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// 100%-wired Software Action catalog & target-bound executor (`[actions]`) plus live Settings self-check.
extension MacCopilotCoordinator {
    func actionRequiresBoundPane(_ call: AirTTYCopilotActionCall) -> Bool {
        switch call.action {
        case "session.split", "session.clear_scrollback", "font.scale", "theme.apply", "sftp.open", "pane.broadcast", "memory.forget_last":
            return true
        case "panel.open":
            let panel = (call.params["panel"]?.stringValue ?? "").lowercased()
            return panel == "sftp" || panel == "files"
        default:
            return false
        }
    }

    func availableActionSchemas(
        boundTarget: MacCopilotBoundTarget?,
        model: AppModel
    ) -> [AirTTYCopilotActionSchema] {
        var schemas: [AirTTYCopilotActionSchema] = [
            .init(name: "panel.open", params: [.init("panel", "string")], confirm: false, descriptionText: "打开软件面板 (settings/snippets/history/worktrees/orchestration)"),
        ]
        if let boundTarget {
            schemas.append(contentsOf: [
                .init(name: "memory.forget_last", params: [.init("count", "int")], confirm: true, descriptionText: "从当前主机副驾记忆按时间倒序删除最近 N 条记录"),
                .init(name: "session.split", params: [.init("direction", "string")], confirm: false, descriptionText: "拆分当前终端窗格 (right/down)"),
                .init(name: "session.clear_scrollback", params: [], confirm: true, descriptionText: "清空当前终端屏幕与回滚历史"),
                .init(name: "font.scale", params: [.init("delta", "int")], confirm: false, descriptionText: "按步进放大或缩小终端字号 (-6..6)"),
                .init(name: "theme.apply", params: [.init("name", "string")], confirm: true, descriptionText: "切换终端配色主题"),
            ])
            if boundTarget.remoteServerID != nil {
                schemas.append(.init(name: "sftp.open", params: [], confirm: false, descriptionText: "打开当前远端主机的 SFTP 文件传输栏"))
            }
            if let tabID = boundTarget.tabID,
               let remote = model.session(byTabID: tabID),
               remote.splitContainer.contains(boundTarget.paneID),
               remote.splitContainer.hasSplits {
                schemas.append(.init(name: "pane.broadcast", params: [.init("enabled", "bool")], confirm: true, descriptionText: "开启或关闭当前多窗格标签页的广播同步输入"))
            }
        }
        return schemas
    }

    func executeActionCall(
        _ call: AirTTYCopilotActionCall,
        boundTarget: MacCopilotBoundTarget?,
        activeAttachment: MacCopilotPaneAttachment?,
        model: AppModel,
        ownerWindow: WorkbenchWindowController?
    ) {
        barErrorMessage = nil
        guard preferences.isEnabled else {
            barErrorMessage = "灵魂副驾当前已关闭，已取消动作执行。"
            return
        }

        if actionRequiresBoundPane(call) {
            guard let target = boundTarget else {
                barErrorMessage = "该动作需要绑定具体的终端窗格。"
                return
            }
            if let activeAttachment, activeAttachment.paneID != target.paneID {
                barErrorMessage = "当前终端已从「\(target.hostDisplayName)」切换到其他窗格，已阻止跨窗格执行动作。"
                return
            }
        }

        let targetAttachment = boundTarget.flatMap { model.copilotAttachment(forPaneID: $0.paneID) }

        switch call.action {
        case "session.split":
            guard let target = boundTarget else {
                barErrorMessage = "未找到可拆分的目标终端窗格。"
                return
            }
            let dir = (call.params["direction"]?.stringValue ?? "right").lowercased()
            let axis: TerminalSplitTree.Axis = (dir == "down" || dir == "vertical") ? .vertical : .horizontal
            guard splitBoundTargetPane(target, axis: axis, model: model) else {
                barErrorMessage = "目标终端窗格已关闭或已达分屏上限，无法继续拆分。"
                return
            }

        case "session.clear_scrollback":
            guard let targetAttachment else {
                barErrorMessage = "未找到可清屏的目标终端窗格。"
                return
            }
            targetAttachment.clearScreen()

        case "sftp.open":
            guard let serverID = boundTarget?.remoteServerID else {
                barErrorMessage = "当前本地终端不支持 SFTP 文件传输面板，请先切换到远端主机。"
                return
            }
            _ = model.workbenchRouter.openSFTP(for: serverID, in: ownerWindow, toggleIfAlreadyShowing: false)

        case "panel.open":
            let panel = (call.params["panel"]?.stringValue ?? "").lowercased()
            switch panel {
            case "sftp", "files":
                guard let serverID = boundTarget?.remoteServerID else {
                    barErrorMessage = "当前本地终端不支持 SFTP 文件传输面板，请先切换到远端主机。"
                    return
                }
                _ = model.workbenchRouter.openSFTP(for: serverID, in: ownerWindow, toggleIfAlreadyShowing: false)
            case "snippets", "palette":
                model.presentCommandPalette(in: ownerWindow)
            case "history", "timeline":
                model.openWorkbenchTranscriptTimeline(in: ownerWindow)
            case "worktrees":
                ownerWindow?.state.worktreeSheetPresented = true
            case "orchestration", "dag":
                model.openWorkbenchOrchestration(.dagCanvas, in: ownerWindow)
            default:
                model.showGlobalSettings(page: .autonomy)
                model.openSettings?()
            }

        case "font.scale":
            guard let targetAttachment else {
                barErrorMessage = "未找到可调整字号的目标终端窗格。"
                return
            }
            let delta = max(-6, min(6, call.params["delta"]?.intValue ?? 1))
            targetAttachment.adjustFontSize(CGFloat(delta))

        case "theme.apply":
            guard let targetAttachment else {
                barErrorMessage = "未找到可应用主题的目标终端窗格。"
                return
            }
            let rawName = (call.params["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lowName = rawName.lowercased()
            guard !lowName.isEmpty,
                  let matched = TerminalColorTheme.allCases.first(where: {
                      $0.rawValue.lowercased().contains(lowName) || $0.title.lowercased().contains(lowName)
                  }) else {
                let options = TerminalColorTheme.allCases.map(\.title).joined(separator: " / ")
                barErrorMessage = "未找到匹配「\(rawName)」的终端配色主题（可选：\(options)）。"
                return
            }
            targetAttachment.applyTheme(matched)

        case "pane.broadcast":
            guard let enabled = call.params["enabled"]?.boolValue,
                  let target = boundTarget,
                  let tabID = target.tabID,
                  let remote = model.session(byTabID: tabID),
                  remote.splitContainer.contains(target.paneID),
                  remote.splitContainer.hasSplits else {
                barErrorMessage = "目标远端标签页当前没有已拆分的多窗格可切换广播输入。"
                return
            }
            remote.splitContainer.setBroadcastInputEnabled(enabled)

        case "memory.forget_last":
            guard let target = boundTarget else {
                barErrorMessage = "删除记忆动作必须绑定当前活动主机窗格（如需全局清空请前往设置 → 灵魂副驾）。"
                return
            }
            let count: Int
            if let rawCount = call.params["count"]?.intValue {
                guard (1...128).contains(rawCount) else {
                    barErrorMessage = "删除记忆条数必须为 1 ~ 128 之间的正整数。"
                    return
                }
                count = rawCount
            } else {
                count = 3
            }
            do {
                let removed = try memoryStore.forgetLast(count: count, hostScope: target.hostScope)
                syncMemoryMetrics()
                if removed == 0 {
                    barErrorMessage = "「\(target.hostDisplayName)」当前没有可删除的副驾记忆记录。"
                    return
                }
            } catch {
                syncMemoryMetrics()
                barErrorMessage = "删除本地记忆失败：\(error.localizedDescription)"
                return
            }

        default:
            barErrorMessage = "未知软件动作：\(call.action)"
            return
        }

        clearBarOutput()
        barDraft = ""
    }

    private func splitBoundTargetPane(
        _ target: MacCopilotBoundTarget,
        axis: TerminalSplitTree.Axis,
        model: AppModel
    ) -> Bool {
        if let tabID = target.tabID {
            if let localTab = model.workbenchApp.localTabs[tabID],
               localTab.contains(target.paneID),
               localTab.canSplit {
                return localTab.split(axis: axis, from: target.paneID) != nil
            }
            if let remoteTab = model.session(byTabID: tabID),
               remoteTab.splitContainer.contains(target.paneID),
               remoteTab.splitContainer.canSplit {
                // Delegate server ownership to `TerminalSplitContainer`, which clones `source.server` of `target.paneID`.
                return remoteTab.splitContainer.split(axis: axis, from: target.paneID) != nil
            }
        }
        for (_, localTab) in model.workbenchApp.localTabs where localTab.contains(target.paneID) && localTab.canSplit {
            return localTab.split(axis: axis, from: target.paneID) != nil
        }
        for remoteTab in model.terminalSessions where remoteTab.splitContainer.contains(target.paneID) && remoteTab.splitContainer.canSplit {
            return remoteTab.splitContainer.split(axis: axis, from: target.paneID) != nil
        }
        return false
    }

    func runSelfCheck() async {
        guard !isRunningSelfCheck else { return }
        isRunningSelfCheck = true
        selfCheckReport = nil
        defer { isRunningSelfCheck = false }

        await refreshRuntimeStatus()
        guard inventory.availability.isReady else {
            let floor = AirTTYCopilotGuards.deterministicRiskFloor(command: "rm -r -f /etc")
            let sampleHost = AirTTYCopilotHostProfile(
                osName: "linux", osVersion: "12", arch: "x86_64", shellName: "bash", shellVersion: "5.2",
                packageManager: "apt", initSystem: "systemd", userland: .gnu, user: "ops", hasSudo: true,
                bins: ["systemctl"], cwd: "/srv/app", services: ["nginx.service"]
            )
            let start = ContinuousClock.now
            let completion = AirTTYCopilotPacket.deterministicBestCompletion(
                host: sampleHost, text: "systemctl status ngi"
            )
            let elapsed = start.duration(to: .now)
            let elapsedMs = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15
            let ok = (floor?.level == .critical) && (completion == "systemctl status nginx") && (elapsedMs < 10.0)
            selfCheckReport = SelfCheckReport(
                passed: ok,
                headline: inventory.availability.statusDescription,
                detail: String(
                    format: "内置确定性高危拦截（rm -r -f /etc → %@）与本地候选补全（%@，%.2f ms）自检%@。配置本地 GGUF 模型后即可启用完整 8 项推理能力。",
                    floor?.level.rawValue ?? "none",
                    completion ?? "<none>",
                    elapsedMs,
                    ok ? "通过" : "异常"
                )
            )
            return
        }

        let host = AirTTYCopilotHostContextProbe.buildLocalMacProfile(workingDirectory: NSHomeDirectory())
        let prompt = AirTTYCopilotPacket.render(task: .nl2cmd, host: host, text: "查看本机正在监听的 TCP 端口")
        do {
            let res = try await inferenceService.complete(.init(task: .nl2cmd, prompt: prompt))
            await refreshRuntimeStatus()
            if let cmd = AirTTYCopilotGuards.parseNL2CmdResponse(res.content) {
                selfCheckReport = SelfCheckReport(
                    passed: true,
                    headline: String(format: "自检通过 · %@ (%.0f ms)", res.modelFileName, res.latencyMilliseconds),
                    detail: "BSD 本机端口查询输出：\(cmd)"
                )
            } else {
                selfCheckReport = SelfCheckReport(passed: false, headline: "推理返回异常输出", detail: res.content)
            }
        } catch {
            selfCheckReport = SelfCheckReport(passed: false, headline: "本地推理自检失败", detail: error.localizedDescription)
        }
    }

    func describeActionCall(
        _ call: AirTTYCopilotActionCall,
        schemas: [AirTTYCopilotActionSchema],
        boundTarget: MacCopilotBoundTarget? = nil
    ) -> String {
        if call.action == "memory.forget_last", let hostName = boundTarget?.hostDisplayName {
            let count = call.params["count"]?.intValue ?? 3
            return "从「\(hostName)」副驾记忆按时间倒序删除最近 \(count) 条记录"
        }
        let base = schemas.first(where: { $0.name == call.action })?.descriptionText ?? call.action
        if call.params.isEmpty { return base }
        let args = call.params.keys.sorted().compactMap { key -> String? in
            switch call.params[key] {
            case .string(let s): return "\(key)=\(s)"
            case .int(let i): return "\(key)=\(i)"
            case .bool(let b): return "\(key)=\(b)"
            case nil: return nil
            }
        }.joined(separator: ", ")
        return "\(base)（\(args)）"
    }

    static func looksLikeSoftwareActionIntent(_ text: String) -> Bool {
        let low = text.lowercased()
        let keywords = [
            "分屏", "split", "面板", "panel", "sftp", "字体", "字号", "font",
            "主题", "配色", "theme", "回滚", "清屏", "scrollback", "广播", "同步输入",
            "broadcast", "忘掉", "删除最近", "记忆", "memory", "设置", "settings",
            "worktree", "dag", "时间线", "片段",
        ]
        return keywords.contains { low.contains($0) }
    }
}
