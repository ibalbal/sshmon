import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SwiftTerm

extension SSHTerminalSession {
    // MARK: - OSC 52 Toast Confirmation, Status Toast & Sticky Command Banner

    func showStatusToast(_ text: String, durationMilliseconds: Int = 2_400) {
        host.showStatusToast(text, durationMilliseconds: durationMilliseconds)
    }

    func stageOSC52ClipboardRequest(text: String, byteCount: Int) {
        host.stageOSC52ClipboardRequest(text: text, byteCount: byteCount)
    }

    func confirmPendingOSC52Clipboard(id: UUID, alwaysAllow: Bool = false) {
        host.confirmPendingOSC52Clipboard(id: id, alwaysAllow: alwaysAllow)
    }

    func dismissPendingOSC52Clipboard(id: UUID) { host.dismissPendingOSC52Clipboard(id: id) }

    func refreshStickyCommandBanner() { host.refreshStickyCommandBanner() }

    func jumpToStickyBannerPrompt() { host.jumpToStickyBannerPrompt() }

    func copyStickyBannerCommandOutput() { host.copyStickyBannerCommandOutput() }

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
           let existing = linkChrome.activeEphemeralForwards.first(where: { $0.remotePort == remotePort }) {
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
        linkChrome.pendingLocalhostForward = PendingLocalhostForwardRequest(
            originalURL: url,
            remotePort: remotePort,
            displayURLText: url.absoluteString
        )
    }

    func confirmPendingLocalhostForward() {
        guard let pending = linkChrome.pendingLocalhostForward else { return }
        linkChrome.pendingLocalhostForward = nil
        startEphemeralLocalhostForwardAndOpen(url: pending.originalURL, remotePort: pending.remotePort)
    }

    func openPendingLocalhostDirectly() {
        guard let pending = linkChrome.pendingLocalhostForward else { return }
        linkChrome.pendingLocalhostForward = nil
        terminal.browserOpener(pending.originalURL)
    }

    func dismissPendingLocalhostForward() {
        linkChrome.pendingLocalhostForward = nil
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
                self.linkChrome.activeEphemeralForwards.removeAll { $0.remotePort == remotePort }
                self.linkChrome.activeEphemeralForwards.append(entry)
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
