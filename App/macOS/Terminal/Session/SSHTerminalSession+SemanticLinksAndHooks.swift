import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SwiftTerm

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

    func jumpToStickyBannerPrompt() {
        guard let banner = overlayState.stickyCommandBanner else { return }
        terminal.jumpToBufferRow(banner.promptBufferRow)
        refreshStickyCommandBanner()
    }

    func copyStickyBannerCommandOutput() {
        guard let banner = overlayState.stickyCommandBanner else { return }
        Task { @MainActor [weak self] in
            guard let self, let activeCore = self.core else { return }
            let snapshot = await activeCore.semanticSnapshot()
            guard let block = snapshot.blocks.first(where: { $0.id == banner.blockID }) else { return }
            _ = await self.terminal.copyCommandBlockOutput(block, revision: snapshot.revision, includeCommand: false)
        }
    }

    func resolveCurrentRemoteDirectory() async -> String? {
        if let container = _splitContainer {
            let active = container.displaySession
            if active !== self {
                return await active.resolveCurrentRemoteDirectory()
            }
        }
        if isDemo {
            return ownWorkingDirectoryForNewTab ?? "/srv/app"
        }
        if status == .connected,
           let identity = currentAttachmentIdentity,
           let maintenance = connectionService?.maintenance {
            do {
                let probed = try await maintenance.cwd(sessionID: identity.attachmentID)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if status == .connected,
                   currentAttachmentIdentity == identity,
                   !probed.isEmpty {
                    publishVerifiedDirectory(probed)
                    return probed
                }
            } catch {
                // Maintenance CWD lookup is best-effort; fall back to last verified directory.
            }
        }
        return ownWorkingDirectoryForNewTab
    }

    func publishVerifiedDirectory(_ rawPath: String) {
        let cleaned = String(
            SSHOutputSanitizer.clean(rawPath)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext { remoteDirectory = displayNext }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            let hostContainer = owningSplitContainer ?? _splitContainer
            let canDriveDirectorySync: Bool
            if let container = hostContainer, container.hasSplits {
                canDriveDirectorySync = container.focusedSessionID == id || container.displaySession.id == id
            } else if let container = hostContainer {
                canDriveDirectorySync = container.displaySession.id == id
            } else {
                canDriveDirectorySync = true
            }
            if canDriveDirectorySync { onRemoteDirectoryChanged?(fullNext) }
        }
    }

    func recordSyncedDirectoryFromSFTP(_ canonicalPath: String) {
        let trimmed = canonicalPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        fullRemoteDirectory = trimmed
        remoteDirectory = TerminalSessionPresentation.shortenDirectory(trimmed, username: server.username)
    }

    // MARK: - Opt-In Zero-Invasion Shell Integration Hook (`zsh` / `bash` / `fish`)

    func injectShellIntegrationHook(shell: TerminalShellIntegration.ShellKind = .auto, silentToast: Bool = false) {
        let bootstrap = TerminalShellIntegration.buildZeroInvasionBootstrapCommand(shell: shell)
        if isDemo {
            showPreview()
            hasInjectedShellIntegration = true
            if !silentToast {
                showStatusToast("已注入零侵入 Shell 语义集成 (OSC 133 + OSC 7)")
            }
            return
        }
        guard status == .connected,
              let activeCore = core,
              activeCore.state.canWrite,
              let target = activeCore.writeTarget else { return }
        hasInjectedShellIntegration = true
        let payload = "\(bootstrap)\r"
        Task { @MainActor in
            _ = await activeCore.deliver(.bytes(Data(payload.utf8)), to: target)
        }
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
            let baseDir = self.ownWorkingDirectoryForNewTab
            do { try self.originalBinding?.validate(in: AirTTYConnectionPresentation.shared.bindingRegistry) } catch {
                self.showStatusToast(error.localizedDescription)
                return
            }
            let sftp = self.resolveOrCreateSFTPSession()
            let outcome = await sftp.openRemotePathFromTerminal(
                path,
                baseDirectory: baseDir,
                line: line,
                column: column,
                preferQuickLook: preferQuickLook,
                onDirectoryOpenSFTPPane: { [weak self] in self?.onOpenSFTP?() }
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
        if let provided = sftpSessionProvider?() { return provided }
        if let fallback = fallbackOwnedSFTPSession { return fallback }
        let created = SSHSFTPSession(
            defaults: appearanceStore.defaults,
            server: server,
            isDemo: isDemo,
            connectionService: connectionService,
            jumpHost: storedJumpHost,
            useSavedCredentials: useSavedCredentialsProvider
        )
        fallbackOwnedSFTPSession = created
        return created
    }

    func handleLocalhostLinkClick(url: URL, remotePort: Int) {
        guard (1...65_535).contains(remotePort) else {
            terminal.browserOpener(url)
            return
        }
        if existingBoundLocalPortProvider == nil,
           let existing = overlayState.activeEphemeralForwards.first(where: { $0.remotePort == remotePort }) {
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
        let generation = coreGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try self.originalBinding?.validate(in: AirTTYConnectionPresentation.shared.bindingRegistry)
                guard let forwarder = self.ephemeralPortForwarder else {
                    throw SSHError.invalidConfiguration("此会话尚未接入端口转发服务。")
                }
                let boundLocalPort = try await forwarder(remotePort, url)
                guard self.coreGeneration == generation else { return }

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
                guard self.coreGeneration == generation else { return }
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
}
