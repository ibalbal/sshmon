import AppKit
import Darwin
import Foundation
import SwiftTerm
import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    // MARK: - OSC 52 Toast Confirmation, Status Toast & Sticky Command Banner

    func showStatusToast(_ text: String, durationMilliseconds: Int = 2_400) {
        statusToastTask?.cancel()
        overlayState.statusToastMessage = text
        let token = UUID()
        statusToastToken = token
        statusToastTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.statusToastToken == token {
                    self.statusToastTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(durationMilliseconds)) } catch { return }
            guard let self, !Task.isCancelled, self.statusToastToken == token else { return }
            if self.overlayState.statusToastMessage == text {
                self.overlayState.statusToastMessage = nil
            }
        }
    }

    func stageOSC52ClipboardRequest(text: String, byteCount: Int) {
        guard !text.isEmpty else { return }
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ↵ ")
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .replacingOccurrences(of: "\r", with: " ↵ ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = String(cleanLabel(singleLine).prefix(80))
        overlayState.pendingOSC52Clipboard = PendingOSC52ClipboardRequest(
            text: text,
            byteCount: byteCount,
            preview: preview.isEmpty ? "(\(byteCount) B)" : preview
        )
    }

    func confirmPendingOSC52Clipboard(alwaysAllow: Bool = false) {
        guard let pending = overlayState.pendingOSC52Clipboard else { return }
        overlayState.pendingOSC52Clipboard = nil
        if alwaysAllow {
            setOSC52Policy(.allow)
        }
        terminal.clipboard.clearContents()
        terminal.clipboard.setString(pending.text, forType: .string)
        flashCopiedBanner()
        terminal.window?.makeFirstResponder(terminal)
    }

    func dismissPendingOSC52Clipboard() {
        overlayState.pendingOSC52Clipboard = nil
        terminal.window?.makeFirstResponder(terminal)
    }

    func refreshStickyCommandBanner() {
        let next = terminal.resolveStickyCommandBanner()
        if overlayState.stickyCommandBanner != next {
            overlayState.stickyCommandBanner = next
        }
    }

    func handleSemanticCommandStateChanged() {
        guard let latest = terminal.getTerminal().semanticCommandBlocks.last else {
            refreshStickyCommandBanner()
            return
        }
        let code: String = switch latest.phase {
        case .prompt: "A"
        case .commandInput: "B"
        case .running: "C"
        case .finished: "D"
        }
        handleSemanticPromptOSC133(code)
    }

    func jumpToStickyBannerPrompt() {
        guard let banner = overlayState.stickyCommandBanner else { return }
        terminal.jumpToBufferRow(banner.promptBufferRow)
        refreshStickyCommandBanner()
    }

    func copyStickyBannerCommandOutput() {
        guard let banner = overlayState.stickyCommandBanner,
              let block = terminal.getTerminal().semanticCommandBlocks.first(where: { $0.id == banner.blockID }) else {
            return
        }
        _ = terminal.copyCommandBlockOutput(block, includeCommand: false)
    }

    // MARK: - Opt-In Zero-Invasion Shell Integration Hook (`zsh` / `bash` / `fish`)

    func injectShellIntegrationHook(shell: TerminalShellIntegration.ShellKind = .auto, silentToast: Bool = false) {
        let bootstrap = TerminalShellIntegration.buildZeroInvasionBootstrapCommand(shell: shell)
        if isDemo {
            showPreview()
            hasInjectedShellIntegration = true
            hasReceivedNativeOSC133 = true
            terminal.feed(text: "\u{1b}]133;A\u{07}\u{1b}]133;B\u{07}")
            if !silentToast {
                showStatusToast("已注入零侵入 Shell 语义集成 (OSC 133 + OSC 7)")
            }
            return
        }
        guard status == .connected, terminal.acceptsShellInput else { return }
        hasInjectedShellIntegration = true
        let payload = "\(bootstrap)\r"
        terminal.sendShellIntegrationBytes(Array(payload.utf8))
        if !silentToast {
            showStatusToast("已注入零侵入 Shell 语义集成 (OSC 133 + OSC 7)")
        }
    }

    // MARK: - Terminal ⇄ SFTP External Editor & 1-Click Localhost Port-Forward Bridge

    func handleSemanticLinkHit(
        _ hit: SemanticLinkHit,
        rawLink: String,
        params: [String: String]
    ) -> Bool {
        _ = rawLink
        _ = params
        switch hit {
        case .web(let url):
            terminal.browserOpener(url)
            return true

        case .file(let path, let line, let column):
            openRemoteFileFromTerminal(path: path, line: line, column: column, preferQuickLook: false)
            return true

        case .localhost(let url, let port):
            handleLocalhostLinkClick(url: url, remotePort: port)
            return true
        }
    }

    func openRemoteFileFromTerminal(
        path: String,
        line: Int? = nil,
        column: Int? = nil,
        preferQuickLook: Bool = false
    ) {
        let basename = (path as NSString).lastPathComponent
        let lineTag = line.map { ":\($0)" } ?? ""
        showStatusToast("正在通过 SFTP 打开 \(basename)\(lineTag)…")

        Task { @MainActor [weak self] in
            guard let self else { return }
            var baseDir = self.ownWorkingDirectoryForNewTab
            if (baseDir?.isEmpty ?? true) && !path.hasPrefix("/") && !path.hasPrefix("~/") {
                baseDir = await self.resolveCurrentRemoteDirectory()
            }
            let sftp = self.resolveOrCreateSFTPSession()
            let outcome = await sftp.openRemotePathFromTerminal(
                path,
                baseDirectory: baseDir,
                line: line,
                column: column,
                preferQuickLook: preferQuickLook,
                onDirectoryOpenSFTPPane: { [weak self] in
                    self?.onOpenSFTP?()
                }
            )
            switch outcome {
            case .openedInEditor(let item):
                self.showStatusToast("已在编辑器打开 \(item.fileName)\(lineTag)（保存自动回传）")
            case .openedInQuickLook:
                self.showStatusToast("已打开快速预览：\(basename)")
            case .navigatedDirectory(let dirPath):
                self.showStatusToast("已在 SFTP 打开目录：\(dirPath)")
            case .failed(let message):
                self.showStatusToast("打开远程文件失败：\(message)", durationMilliseconds: 3_500)
            }
        }
    }

    private func resolveOrCreateSFTPSession() -> SSHSFTPSession {
        if let provided = sftpSessionProvider?() {
            return provided
        }
        if let fallback = fallbackOwnedSFTPSession {
            return fallback
        }
        let created = SSHSFTPSession(
            server: server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: storedJumpHost,
            useSavedCredentials: useSavedCredentialsProvider,
            netdURLProvider: netdURLProvider,
            meshControlSocketProvider: meshControlSocketProvider,
            ensureMeshDaemonReady: ensureMeshDaemonReadyProvider
        )
        fallbackOwnedSFTPSession = created
        return created
    }

    func handleLocalhostLinkClick(url: URL, remotePort: Int) {
        guard (1...65_535).contains(remotePort) else {
            terminal.browserOpener(url)
            return
        }
        if let existing = overlayState.activeEphemeralForwards.first(where: { $0.remotePort == remotePort }) {
            let rewritten = Self.rewriteLocalhostURL(url, localPort: existing.localPort)
            terminal.browserOpener(rewritten)
            showStatusToast("已通过本地转发 127.0.0.1:\(existing.localPort) 打开")
            return
        }
        if let boundPort = existingBoundLocalPortProvider?(remotePort), (1...65_535).contains(boundPort) {
            let rewritten = Self.rewriteLocalhostURL(url, localPort: boundPort)
            terminal.browserOpener(rewritten)
            showStatusToast("已通过已有端口转发 127.0.0.1:\(boundPort) 打开")
            return
        }
        overlayState.pendingLocalhostForward = PendingLocalhostForwardRequest(
            originalURL: url,
            remotePort: remotePort,
            displayURLText: url.absoluteString
        )
    }

    func confirmPendingLocalhostForward() {
        guard let pending = overlayState.pendingLocalhostForward else { return }
        overlayState.pendingLocalhostForward = nil
        startEphemeralLocalhostForwardAndOpen(url: pending.originalURL, remotePort: pending.remotePort)
    }

    func openPendingLocalhostDirectly() {
        guard let pending = overlayState.pendingLocalhostForward else { return }
        overlayState.pendingLocalhostForward = nil
        terminal.browserOpener(pending.originalURL)
    }

    func dismissPendingLocalhostForward() {
        overlayState.pendingLocalhostForward = nil
    }

    func startEphemeralLocalhostForwardAndOpen(url: URL, remotePort: Int) {
        showStatusToast("正在建立本地端口转发 :\(remotePort)…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let boundLocalPort: Int
                if let forwarder = self.ephemeralPortForwarder {
                    boundLocalPort = try await forwarder(remotePort, url)
                } else if self.isDemo {
                    boundLocalPort = remotePort
                } else {
                    boundLocalPort = Self.chooseAvailableLoopbackPort(preferred: remotePort)
                }

                let rewritten = Self.rewriteLocalhostURL(url, localPort: boundLocalPort)
                let entry = EphemeralPortForward(
                    ruleID: UUID(),
                    localPort: boundLocalPort,
                    remotePort: remotePort,
                    localURL: rewritten
                )
                self.overlayState.activeEphemeralForwards.removeAll { $0.remotePort == remotePort }
                self.overlayState.activeEphemeralForwards.append(entry)
                self.terminal.browserOpener(rewritten)
                self.showStatusToast("已转发 127.0.0.1:\(boundLocalPort) → 远端 :\(remotePort) 并打开浏览器")
            } catch {
                let cleaned = SSHOutputSanitizer.clean(error.localizedDescription)
                self.showStatusToast("端口转发失败：\(cleaned)", durationMilliseconds: 3_600)
            }
        }
    }

    nonisolated static func rewriteLocalhostURL(_ original: URL, localPort: Int) -> URL {
        guard var components = URLComponents(url: original, resolvingAgainstBaseURL: false) else {
            return original
        }
        if components.scheme == nil || components.scheme?.isEmpty == true {
            components.scheme = "http"
        }
        components.host = "127.0.0.1"
        components.port = localPort
        return components.url ?? original
    }

    nonisolated static func chooseAvailableLoopbackPort(preferred: Int) -> Int {
        if (1024...65_535).contains(preferred), canBindLoopbackPort(UInt16(preferred)) {
            return preferred
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return preferred }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return preferred }
        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard got == 0 else { return preferred }
        let port = Int(UInt16(bigEndian: assigned.sin_port))
        return port > 0 ? port : preferred
    }

    private nonisolated static func canBindLoopbackPort(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }
}
