import Foundation
import SSHMonCore
import SSHMonShared

/// Pure presentation helpers replacing the display-only functions of deleted `TerminalTitleResolver`
/// and `TerminalDirectoryTracker`. Activity detection, title resolution, directory tracking, and
/// approval/quota probing are exclusively owned by `SSHMonCore` plugins (`TerminalSessionState`).
enum TerminalSessionPresentation {
    static let maxActiveCommandLength = 42

    static func summarizeSubmittedCommand(_ rawCommand: String) -> String? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first else { return nil }
        let executable = (first as NSString).lastPathComponent.lowercased()
        let instantBuiltins: Set<String> = ["cd", "pwd", "clear", "cls", "reset", "exit", "logout", "true", "false"]
        if instantBuiltins.contains(executable) { return nil }
        let normalizedTokens = tokens.prefix(4).map { token -> String in
            if token.hasPrefix("/") && token.count > 16 {
                return (token as NSString).lastPathComponent
            }
            return token
        }
        return String(normalizedTokens.joined(separator: " ").prefix(maxActiveCommandLength))
    }

    static func tabActivityState(from activity: TerminalActivity) -> SSHTerminalSession.TabActivityState {
        switch activity {
        case .unstarted: .unstarted
        case .connecting: .connecting
        case .idlePrompt: .idlePrompt
        case .runningCommand: .runningCommand
        case .waitingApproval: .waitingApproval
        case .interactiveIdle: .interactiveIdle
        case .interactiveTUI: .interactiveTUI
        case .abnormal: .abnormal
        }
    }

    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        let cleaned = String(
            directory.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "~" else { return nil }
        if cleaned.hasPrefix("~/") {
            let sub = String(cleaned.dropFirst(2))
            guard !sub.isEmpty else { return nil }
            let escapedSub = sub.replacingOccurrences(of: "'", with: "'\\''")
            return "cd -- \"$HOME\"/'\(escapedSub)'"
        }
        return "cd -- \(SSHShellView.shellEscapePath(cleaned))"
    }

    static func shortenDirectory(_ raw: String, username: String = "") -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return "" }
        if !username.isEmpty {
            for homePrefix in ["/home/\(username)", "/Users/\(username)"] {
                if path == homePrefix {
                    path = "~"
                    break
                } else if path.hasPrefix(homePrefix + "/") {
                    path = "~" + path.dropFirst(homePrefix.count)
                    break
                }
            }
        }
        if path == "/root" {
            path = "~"
        } else if path.hasPrefix("/root/") {
            path = "~/" + path.dropFirst(6)
        }
        if path.count <= 18 { return path }
        let isHome = path.hasPrefix("~/")
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if components.count >= 2 {
            let tail = components.suffix(2).joined(separator: "/")
            let formatted = isHome ? "~/…/\(tail)" : "…/\(tail)"
            if formatted.count <= 22 { return formatted }
        }
        if let last = components.last {
            return String((isHome ? "~/…/\(last)" : "…/\(last)").prefix(22))
        }
        return String(path.prefix(18))
    }

    static func isGenericInteractiveCLITitle(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        let generic: Set<String> = [
            "claude", "claude code", "codex", "codex cli", "gemini", "gemini cli",
            "opencode", "aider", "qwen", "qwen code", "cursor-agent", "agy", "ai"
        ]
        return generic.contains(lower)
    }

    static func tabActivitySubtitle(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        isHistoryOnly: Bool,
        isObserverReadOnly: Bool,
        controllerDeviceName: String?,
        activityState: SSHTerminalSession.TabActivityState,
        activeCommand: String,
        compactDirectoryLabel: String
    ) -> String {
        if isHistoryOnly { return "上次画面 · 只读" }
        switch status {
        case .idle:
            return "尚未连接"
        case .connecting:
            return "正在连接…"
        case .daemonRestarting:
            return L10n.tr("连接服务重启中…")
        case .failed:
            return "连接失败"
        case .ended:
            return hasStarted ? "连接已中断" : "会话已结束"
        case .preview:
            switch activityState {
            case .interactiveTUI: return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .waitingApproval: return activeCommand.isEmpty ? "AI 待拍板确认" : "\(activeCommand) · 待拍板"
            case .interactiveIdle: return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand: return activeCommand.isEmpty ? "正在输出…" : activeCommand
            default: return compactDirectoryLabel.isEmpty ? "终端预览" : "\(compactDirectoryLabel) · 预览"
            }
        case .connected:
            if isObserverReadOnly {
                if let holder = controllerDeviceName, !holder.isEmpty {
                    return "旁观 · 只读（\(holder)）"
                }
                return "旁观 · 只读"
            }
            switch activityState {
            case .interactiveTUI: return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .waitingApproval: return activeCommand.isEmpty ? "AI 待拍板确认" : "\(activeCommand) · 待拍板"
            case .interactiveIdle: return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand: return activeCommand.isEmpty ? "正在输出…" : activeCommand
            default: return compactDirectoryLabel.isEmpty ? "空闲待命" : "\(compactDirectoryLabel) · 空闲"
            }
        }
    }

    static func tabDisplayLabel(
        status: SSHTerminalSession.Status,
        hasStarted: Bool,
        isHistoryOnly: Bool,
        instanceNumber: Int,
        tabServerTitle: String,
        activeCommand: String,
        inAlternateScreen: Bool,
        activityState: SSHTerminalSession.TabActivityState,
        compactDirectoryLabel: String,
        ordinal: Int,
        sameServerCount: Int,
        isWorkspaceServer: Bool,
        hasMultipleServersInBar: Bool
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isSameServer = isWorkspaceServer || !hasMultipleServersInBar
        let serverPrefix: String? = {
            guard !isSameServer else { return nil }
            return tabServerTitle.isEmpty ? nil : String(tabServerTitle.prefix(10))
        }()
        let badge: String? = sameServerCount > 1
            ? "#\(instanceNumber > 1 ? instanceNumber : max(1, ordinal))"
            : nil

        if isHistoryOnly {
            let label = !activeCommand.isEmpty
                ? activeCommand
                : (!compactDirectoryLabel.isEmpty ? compactDirectoryLabel : "上次画面")
            return (badge, label, serverPrefix, false)
        }

        switch status {
        case .connecting:
            return (badge, "正在连接…", serverPrefix, false)
        case .daemonRestarting:
            return (badge, L10n.tr("连接服务重启中…"), serverPrefix, false)
        case .failed:
            return (badge, "连接失败", serverPrefix, false)
        case .ended:
            return (badge, hasStarted ? "已断开" : "已结束", serverPrefix, false)
        case .idle, .preview, .connected:
            if !activeCommand.isEmpty {
                let isInteractive = (activityState == .interactiveIdle || activityState == .waitingApproval)
                let hasNonASCII = activeCommand.unicodeScalars.contains { $0.value > 0x7F }
                let startsWithCapitalPhrase = activeCommand.first?.isUppercase == true && activeCommand.contains(" ")
                if (isInteractive && !isGenericInteractiveCLITitle(activeCommand))
                    || hasNonASCII
                    || (inAlternateScreen && startsWithCapitalPhrase) {
                    return (badge, activeCommand, serverPrefix, false)
                }
                let isNatural = isInteractive && activeCommand.contains(" ")
                return (badge, activeCommand, serverPrefix, !isNatural)
            }
            let dir = compactDirectoryLabel
            if status == .connected || status == .preview {
                if inAlternateScreen || activityState == .interactiveTUI {
                    let lastComp = (dir as NSString).lastPathComponent
                    let tuiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "全屏交互" : "交互 · \(lastComp)"
                    return (badge, tuiLabel, serverPrefix, false)
                }
                if activityState == .interactiveIdle || activityState == .waitingApproval {
                    let lastComp = (dir as NSString).lastPathComponent
                    let aiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "AI 终端" : "AI · \(lastComp)"
                    return (badge, aiLabel, serverPrefix, false)
                }
            }
            if !dir.isEmpty && dir != "~" {
                return (badge, dir, serverPrefix, false)
            }
            if status == .connected || status == .preview {
                if dir == "~" {
                    let homeLabel = (sameServerCount > 1 || serverPrefix != nil) ? "~" : "终端 · ~"
                    return (badge, homeLabel, serverPrefix, false)
                }
                return (badge, "终端", serverPrefix, false)
            }
            return (badge, "终端", serverPrefix, false)
        }
    }
}
