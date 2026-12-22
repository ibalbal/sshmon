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
        guard let validServer = MeshShareLinkParser.validateServerURL(serverURLInput) else {
            let trimmedURL = serverURLInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmedURL.hasPrefix("http://") {
                setBanner("安全拦截：公网协调服务器必须使用 https:// 加密协议（仅本机 127.0.0.1 调试允许 http://）。", isError: true, source: .operation)
            } else {
                setBanner("协调服务器地址无效，请输入完整的 https:// 服务器地址。", isError: true, source: .operation)
            }
            return
        }
        guard !cleanUser.isEmpty else {
            setBanner("请输入组网账号用户名。", isError: true, source: .operation)
            return
        }
        guard !cleanPassword.isEmpty else {
            setBanner("请输入登录密码。", isError: true, source: .operation)
            return
        }
        if isRegister && cleanPassword.count < 8 {
            setBanner("安全策略要求：新账号密码长度至少为 8 位字符。", isError: true, source: .operation)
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
            setBanner("演示模式：已切换账号预览为 @\(cleanLabel(cleanUser))。", isError: false, source: .operation)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else {
            if !trimmedTOTP.isEmpty && isTOTPModalPresented && !bannerMessage.isEmpty {
                totpModalError = bannerMessage
                clearBanner()
            }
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
            applyStatus(next)
            onPeersUpdatedForSync?()
            triggerLocalNetworkAuthorizationIfNeeded()
            setBanner(isRegister ? "注册成功并已接入组网协调服务器。" : "登录成功，本机组网节点已上线。", isError: false, source: .operation)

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
            let rawMessage = cleanLabel(error.localizedDescription)
            let msg = rawMessage.isEmpty ? "身份验证失败，请稍后重试。" : rawMessage
            let isTOTP = !isRegister && Self.isTOTPChallengeError(error, cleanedMessage: msg)

            if !isRegister && trimmedTOTP.isEmpty && isTOTP {
                pendingTOTPUsername = cleanUser
                pendingTOTPContext = PendingTOTPContext(username: cleanUser, password: cleanPassword, deviceName: resolvedDevice)
                if origin != .unspecified {
                    totpChallengeOrigin = origin
                }
                totpRequiredForLogin = true
                isTOTPModalPresented = true
                totpModalError = ""
                clearBanner()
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
                clearBanner()
            } else {
                cancelTOTPChallenge()
                setBanner(msg, isError: true, source: .operation)
            }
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
        isTOTPModalPresented = false
        totpRequiredForLogin = false
        totpModalError = ""
        pendingTOTPUsername = ""
        totpChallengeOrigin = .unspecified
        pendingTOTPContext = nil
    }

    nonisolated static func isTOTPChallengeError(_ error: Error, cleanedMessage: String? = nil) -> Bool {
        if error is MeshTOTPChallengeError {
            return true
        }
        if let ipcError = error as? MeshIPCError, ipcError.isTOTPRequired {
            return true
        }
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

    func logout() async {
        cancelTOTPChallenge()
        resetServerSyncState()
        await onWillLogoutAccount?()
        if isDemo {
            status.loggedIn = false
            status.signalConnected = false
            setBanner("演示模式：已退出组网预览会话。", isError: false, source: .operation)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let next = try await client.logout()
            latestCreatedShare = nil
            applyStatus(next)
            setBanner("已退出组网账号并断开所有对端隧道。", isError: false, source: .operation)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true, source: .operation)
        }
    }
}
