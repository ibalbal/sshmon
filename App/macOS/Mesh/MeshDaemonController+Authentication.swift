import Foundation
import SSHMonCore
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
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = PasteableSecureField.sanitize(password)
        let trimmedTOTP = totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let inTwoFactorModal = !trimmedTOTP.isEmpty && isTOTPModalPresented
        let boundTOTPGeneration: UInt64? = inTwoFactorModal ? totpChallengeGeneration : nil
        guard let validServer = MeshShareLinkParser.validateServerURL(serverURLInput) else {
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

        if isRegister {
            cancelTOTPChallenge()
        }

        if isDemo {
            var next = Self.makeDemoStatus()
            next.serverUrl = validServer
            next.user?.username = cleanUser
            status = next
            cancelTOTPChallenge()
            setOperationBanner("演示模式：已切换账号预览为 @\(cleanLabel(cleanUser))。", isError: false)
            return
        }

        if inTwoFactorModal {
            totpModalError = ""
        } else {
            clearOperationBanner()
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else {
            return
        }
        if let boundTOTPGeneration,
           !isTOTPModalPresented || totpChallengeGeneration != boundTOTPGeneration {
            return
        }

        do {
            let next = isRegister
                ? try await client.register(serverURL: validServer, username: cleanUser, password: cleanPassword, deviceName: resolvedDevice)
                : try await client.loginWithTOTP(
                    serverURL: validServer,
                    username: cleanUser,
                    password: cleanPassword,
                    totpCode: trimmedTOTP,
                    deviceName: resolvedDevice,
                    timeout: 20
                )
            serverURLInput = validServer
            cancelTOTPChallenge()
            markServerSyncStarted()
            adoptDaemon(next)
            onPeersUpdatedForSync?()
            triggerLocalNetworkAuthorizationIfNeeded()
            setOperationBanner(isRegister ? "注册成功并已接入组网协调服务器。" : "登录成功，本机组网节点已上线。", isError: false)

            Task { [weak self] in
                guard let self, !self.isDemo, !self.isShuttingDown, self.status.loggedIn else { return }
                if let refreshed = try? await self.client.refreshPeers(), !self.isShuttingDown {
                    self.applyStatus(refreshed)
                    self.onPeersUpdatedForSync?()
                }
                if self.onPeersUpdatedForSync == nil, case .syncing = self.serverSyncState {
                    self.resetServerSyncState()
                }
            }
        } catch {
            if presentIncompatibleNetd(error) {
                if let boundTOTPGeneration,
                   isTOTPModalPresented && totpChallengeGeneration == boundTOTPGeneration {
                    totpModalError = ""
                }
                clearOperationBanner()
                return
            }
            if Self.isDaemonTransportFailure(error) {
                if let boundTOTPGeneration,
                   isTOTPModalPresented && totpChallengeGeneration == boundTOTPGeneration {
                    totpModalError = ""
                }
                setDaemonLifecycleFeedback(.daemonError, content: Self.daemonErrorContent(for: error))
                return
            }
            if let boundTOTPGeneration,
               !isTOTPModalPresented || totpChallengeGeneration != boundTOTPGeneration {
                return
            }
            let rawMessage = cleanLabel(error.localizedDescription)
            let msg = rawMessage.isEmpty ? "身份验证失败，请稍后重试。" : rawMessage
            let isTOTP = !isRegister && Self.isTOTPChallengeError(error, cleanedMessage: msg)

            if !isRegister && trimmedTOTP.isEmpty && isTOTP {
                totpChallengeGeneration &+= 1
                pendingTOTPUsername = cleanUser
                pendingTOTPContext = PendingTOTPContext(username: cleanUser, password: cleanPassword, deviceName: resolvedDevice)
                if origin != .unspecified {
                    totpChallengeOrigin = origin
                }
                totpRequiredForLogin = true
                isTOTPModalPresented = true
                totpModalError = ""
                clearOperationBanner()
            } else if !isRegister && !trimmedTOTP.isEmpty && (isTOTP || isTOTPModalPresented) {
                if isTOTP {
                    totpRequiredForLogin = true
                }
                if pendingTOTPUsername.isEmpty {
                    pendingTOTPUsername = cleanUser
                }
                if origin != .unspecified {
                    totpChallengeOrigin = origin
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

    func cancelTOTPChallenge() {
        totpChallengeGeneration &+= 1
        isTOTPModalPresented = false
        totpRequiredForLogin = false
        totpModalError = ""
        pendingTOTPUsername = ""
        totpChallengeOrigin = .unspecified
        pendingTOTPContext = nil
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
        resetServerSyncState()
        await onWillLogoutAccount?()
        if isDemo {
            status.loggedIn = false
            status.signalConnected = false
            setOperationBanner("演示模式：已退出组网预览会话。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let next = try await client.logout()
            latestCreatedShare = nil
            adoptDaemon(next)
            setOperationBanner("已退出组网账号并断开所有对端隧道。", isError: false)
        } catch {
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
