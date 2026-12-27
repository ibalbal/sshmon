import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Authentication & Two-Factor Challenge

    func authenticate(
        isRegister: Bool,
        username: String,
        password: String,
        totpCode: String = "",
        deviceName: String,
        origin: TOTPChallengeOrigin = .sidebarAccountSheet
    ) async {
        guard !Task.isCancelled, !isShuttingDown, beginAuthenticationSubmission() else { return }
        defer { endAuthenticationSubmission() }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = PasteableSecureField.sanitize(password)
        let trimmedTOTP = totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let inTwoFactorModal = !trimmedTOTP.isEmpty && isTOTPModalPresented
        let expectedTOTPContext: PendingTOTPContext? = inTwoFactorModal ? pendingTOTPContext : nil

        if let expectedTOTPContext {
            guard let currentServer = MeshShareLinkParser.validateServerURL(serverURLInput),
                  Self.isSameServerURL(currentServer, expectedTOTPContext.serverURL) else {
                cancelTOTPChallenge()
                return
            }
        }

        guard let validatedServer = MeshShareLinkParser.validateServerURL(serverURLInput) else {
            let trimmedURL = serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmedURL.hasPrefix("http://") {
                presentAuthenticationFailure(
                    "安全拦截：公网协调服务器必须使用 https:// 加密协议（仅本机 127.0.0.1 调试允许 http://）。",
                    inTwoFactorModal: inTwoFactorModal
                )
            } else {
                presentAuthenticationFailure(
                    "协调服务器地址无效，请输入完整的 https:// 服务器地址。",
                    inTwoFactorModal: inTwoFactorModal
                )
            }
            return
        }
        let validServer = expectedTOTPContext?.serverURL ?? validatedServer

        guard !cleanUser.isEmpty else {
            presentAuthenticationFailure("请输入组网账号用户名。", inTwoFactorModal: inTwoFactorModal)
            return
        }
        guard !cleanPassword.isEmpty else {
            presentAuthenticationFailure("请输入登录密码。", inTwoFactorModal: inTwoFactorModal)
            return
        }
        if isRegister && cleanPassword.count < 8 {
            presentAuthenticationFailure("安全策略要求：新账号密码长度至少为 8 位字符。", inTwoFactorModal: inTwoFactorModal)
            return
        }
        let resolvedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultDeviceName()
            : deviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        if isRegister || !inTwoFactorModal {
            clearTOTPChallengeState()
        }
        totpChallengeGeneration &+= 1

        if isDemo {
            var next = Self.makeDemoStatus()
            next.serverUrl = validServer
            next.user?.username = cleanUser
            status = next
            cancelTOTPChallenge()
            setOperationBanner("演示模式：已切换账号预览为 @\(cleanLabel(cleanUser))。", isError: false)
            return
        }

        let submission = AuthenticationSubmission(
            isRegister: isRegister,
            serverURL: validServer,
            username: cleanUser,
            password: cleanPassword,
            totpCode: trimmedTOTP,
            deviceName: resolvedDevice,
            origin: origin,
            inTwoFactorModal: inTwoFactorModal,
            expectedTOTPContext: expectedTOTPContext,
            baselineStatus: status,
            generation: totpChallengeGeneration
        )

        if submission.inTwoFactorModal {
            totpModalError = ""
        } else {
            clearOperationBanner()
        }

        guard await requireDaemon(silent: false) else {
            return
        }
        guard submission.isCurrent(in: self) else {
            return
        }
        guard submission.matchesBaselineAccount(status) else {
            if isTOTPModalPresented || totpRequiredForLogin || pendingTOTPContext != nil {
                cancelTOTPChallenge()
            }
            return
        }

        do {
            let next = submission.isRegister
                ? try await client.register(
                    serverURL: submission.serverURL,
                    username: submission.username,
                    password: submission.password,
                    deviceName: submission.deviceName
                )
                : try await client.loginWithTOTP(
                    serverURL: submission.serverURL,
                    username: submission.username,
                    password: submission.password,
                    totpCode: submission.totpCode,
                    deviceName: submission.deviceName,
                    timeout: 20
                )
            guard submission.isCurrent(in: self),
                  submission.matchesPostSendAccount(current: status, next: next) else {
                let shouldClearStaleChallenge = submission.isCurrent(in: self)
                    && (isTOTPModalPresented || totpRequiredForLogin || pendingTOTPContext != nil)
                _ = await awaitIndependentAuthoritativeStatusRefresh()
                if shouldClearStaleChallenge && submission.isCurrent(in: self) {
                    cancelTOTPChallenge()
                }
                return
            }
            completeAuthenticationSuccess(next: next, submission: submission)
        } catch {
            if error is CancellationError || !submission.isCurrent(in: self) {
                _ = await awaitIndependentAuthoritativeStatusRefresh()
                return
            }
            if presentIncompatibleNetd(error) {
                if submission.inTwoFactorModal {
                    totpModalError = ""
                }
                clearOperationBanner()
                return
            }
            if Self.isDaemonTransportFailure(error) {
                // Request was already sent and the outcome is unknown: query authoritative
                // status independently of UI task cancellation and never resend credentials.
                let refreshed = await awaitIndependentAuthoritativeStatusRefresh()
                guard submission.isCurrent(in: self) else {
                    return
                }
                if refreshed && submission.matchesAuthoritativeLogin(status) {
                    completeAuthenticationSuccess(next: nil, submission: submission)
                    return
                }
                if submission.inTwoFactorModal {
                    totpModalError = ""
                }
                let hasUpgradeNotice = netdNotices.contains(.appUpdateRequired)
                    || netdNotices.contains(.restartPending(sessions: nil, featuresLimited: true))
                if !hasUpgradeNotice {
                    setDaemonLifecycleFeedback(.daemonError, content: Self.daemonErrorContent(for: error))
                }
                return
            }
            let rawMessage = cleanLabel(error.localizedDescription)
            let msg = rawMessage.isEmpty ? "身份验证失败，请稍后重试。" : rawMessage
            let isTOTP = !submission.isRegister && Self.isTOTPChallengeError(error, cleanedMessage: msg)

            if !submission.isRegister && submission.totpCode.isEmpty && isTOTP {
                totpChallengeGeneration &+= 1
                pendingTOTPUsername = submission.username
                pendingTOTPContext = PendingTOTPContext(
                    serverURL: submission.serverURL,
                    username: submission.username,
                    password: submission.password,
                    deviceName: submission.deviceName
                )
                if submission.origin != .unspecified {
                    totpChallengeOrigin = submission.origin
                }
                totpRequiredForLogin = true
                isTOTPModalPresented = true
                totpModalError = ""
                clearOperationBanner()
            } else if !submission.isRegister && !submission.totpCode.isEmpty && (isTOTP || isTOTPModalPresented) {
                if isTOTP {
                    totpRequiredForLogin = true
                }
                if pendingTOTPUsername.isEmpty {
                    pendingTOTPUsername = submission.username
                }
                if pendingTOTPContext == nil {
                    pendingTOTPContext = PendingTOTPContext(
                        serverURL: submission.serverURL,
                        username: submission.username,
                        password: submission.password,
                        deviceName: submission.deviceName
                    )
                }
                if submission.origin != .unspecified {
                    totpChallengeOrigin = submission.origin
                }
                isTOTPModalPresented = true
                totpModalError = msg
                clearOperationBanner()
            } else {
                cancelTOTPChallenge()
                setOperationBanner(msg, isError: true)
            }
        }
    }

    @discardableResult
    private func awaitIndependentAuthoritativeStatusRefresh() async -> Bool {
        guard !isDemo, !isShuttingDown else { return false }
        let refreshTask = Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown else { return false }
            return await self.refreshStatusSilently()
        }
        let verified = await refreshTask.value
        if !verified && !isShuttingDown {
            setOperationBanner(L10n.tr("未能核实登录结果"), isError: true)
        }
        return verified
    }

    private func completeAuthenticationSuccess(
        next: MeshDaemonStatus?,
        submission: AuthenticationSubmission
    ) {
        if serverURLInput != submission.serverURL {
            serverURLInput = submission.serverURL
        }
        cancelTOTPChallenge()
        markServerSyncStarted()
        if let next {
            adoptDaemon(next)
        }
        onPeersUpdatedForSync?()
        triggerLocalNetworkAuthorizationIfNeeded()
        setOperationBanner(
            submission.isRegister ? "注册成功并已接入组网协调服务器。" : "登录成功，本机组网节点已上线。",
            isError: false
        )

        let postLoginGeneration = totpChallengeGeneration
        Task { [weak self] in
            guard let self, !self.isDemo, !self.isShuttingDown,
                  self.totpChallengeGeneration == postLoginGeneration,
                  self.status.loggedIn else { return }
            do {
                let refreshed = try await self.client.refreshPeers()
                guard !self.isShuttingDown,
                      self.totpChallengeGeneration == postLoginGeneration else { return }
                self.applyStatus(refreshed)
                self.onPeersUpdatedForSync?()
            } catch {
                guard !self.isShuttingDown,
                      self.totpChallengeGeneration == postLoginGeneration else { return }
                if !(error is CancellationError) {
                    NSLog("AirTTY: post-login peer refresh failed: %@", String(describing: error))
                }
            }
            if self.onPeersUpdatedForSync == nil,
               self.totpChallengeGeneration == postLoginGeneration,
               case .syncing = self.serverSyncState {
                self.resetServerSyncState()
            }
        }
    }

    private func presentAuthenticationFailure(_ message: String, inTwoFactorModal: Bool) {
        if inTwoFactorModal {
            totpModalError = message
            clearOperationBanner()
        } else {
            setOperationBanner(message, isError: true)
        }
    }

    func submitTOTPChallenge(
        code: String,
        fallbackUsername: String = "",
        fallbackPassword: String = "",
        fallbackDeviceName: String = "",
        origin: TOTPChallengeOrigin = .sidebarAccountSheet
    ) async {
        guard isTOTPModalPresented else { return }
        if let context = pendingTOTPContext {
            guard let currentServer = MeshShareLinkParser.validateServerURL(serverURLInput),
                  Self.isSameServerURL(currentServer, context.serverURL) else {
                cancelTOTPChallenge()
                return
            }
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            totpModalError = "请输入完整的两步验证码或应急恢复码。"
            return
        }
        let resolvedUser = pendingTOTPContext?.username ?? fallbackUsername
        let resolvedPassword = pendingTOTPContext?.password ?? fallbackPassword
        let resolvedDevice = pendingTOTPContext?.deviceName ?? fallbackDeviceName
        let resolvedOrigin = origin != .unspecified ? origin : totpChallengeOrigin
        await authenticate(
            isRegister: false,
            username: resolvedUser,
            password: resolvedPassword,
            totpCode: trimmed,
            deviceName: resolvedDevice,
            origin: resolvedOrigin
        )
    }

    private func clearTOTPChallengeState() {
        isTOTPModalPresented = false
        totpRequiredForLogin = false
        totpModalError = ""
        pendingTOTPUsername = ""
        totpChallengeOrigin = .unspecified
        pendingTOTPContext = nil
    }

    func cancelTOTPChallenge() {
        totpChallengeGeneration &+= 1
        clearTOTPChallengeState()
    }

    func cancelPendingAuthentication() {
        cancelTOTPChallenge()
    }

    nonisolated static func isTOTPChallengeError(_ error: Error, cleanedMessage: String? = nil) -> Bool {
        if error is MeshTOTPChallengeError { return true }
        if let ipcError = error as? MeshIPCError, ipcError.isTOTPRequired { return true }
        let msg = cleanedMessage ?? cleanLabel(error.localizedDescription)
        let lower = msg.lowercased()
        return msg.contains("两步验证")
            || msg.contains("双因子")
            || msg.contains("动态验证码")
            || msg.contains("动态口令")
            || msg.contains("恢复码")
            || lower.contains("2fa")
            || lower.contains("totp")
            || lower.contains("two-factor")
            || lower.contains("recovery code")
    }

    /// Distinguishes local daemon / control-channel / response-decoding
    /// failures from remote coordinator API / authentication rejections so
    /// daemon failures stay in `daemonLifecycleFeedback` and never invalidate
    /// user 2FA OTP input across Direct and MAS tracks.
    nonisolated static func isDaemonTransportFailure(_ error: any Error) -> Bool {
        if error is MeshIPCFailure || error is POSIXError {
            return true
        }
        if let ipcError = error as? MeshIPCError {
            switch ipcError {
            case .daemonUnavailable, .socketPermissionDenied, .invalidSocketPath,
                 .peerUIDMismatch, .timedOut, .malformedHTTPResponse, .responseTooLarge,
                 .decodingFailed:
                return true
            case .apiError, .totpRequired, .sessionsChanged:
                return false
            }
        }
        if let connError = error as? AirTTYConnError {
            return connError.code == .daemonUnavailable || connError.stage == .channel
        }
        return false
    }

    func logout() async {
        cancelTOTPChallenge()
        let logoutGeneration = totpChallengeGeneration
        resetServerSyncState()
        await onWillLogoutAccount?()
        guard !Task.isCancelled, !isShuttingDown, totpChallengeGeneration == logoutGeneration else {
            return
        }
        if isDemo {
            status.loggedIn = false
            status.signalConnected = false
            setOperationBanner("演示模式：已退出组网预览会话。", isError: false)
            return
        }
        isPerformingOperation = true
        defer { isPerformingOperation = false }
        do {
            let next = try await client.logout()
            guard !Task.isCancelled, !isShuttingDown, totpChallengeGeneration == logoutGeneration else {
                return
            }
            latestCreatedShare = nil
            adoptDaemon(next)
            setOperationBanner("已退出组网账号并断开所有对端隧道。", isError: false)
        } catch {
            if error is CancellationError || Task.isCancelled || isShuttingDown || totpChallengeGeneration != logoutGeneration {
                return
            }
            if presentIncompatibleNetd(error) {
                clearOperationBanner()
            } else if Self.isDaemonTransportFailure(error) {
                setDaemonLifecycleFeedback(.daemonError, content: Self.daemonErrorContent(for: error))
            } else {
                let raw = cleanLabel(error.localizedDescription)
                setOperationBanner(raw.isEmpty ? "退出登录失败，请稍后重试。" : raw, isError: true)
            }
        }
    }
}
