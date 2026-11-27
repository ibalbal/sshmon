import SSHMonCore
import Foundation
import Observation
import UIKit

@Observable
@MainActor
public final class AuthStore {
    public private(set) var authBundle: MobileAuthBundle?
    public private(set) var daemonStatus: MeshDaemonStatus = MeshDaemonStatus()
    public private(set) var isAuthenticating: Bool = false
    public var authErrorMessage: String = ""
    public var isTOTPChallengePresented: Bool = false
    public var totpErrorMessage: String = ""
    public private(set) var trustedHostKeys: [MobileTrustedHostKey] = []

    public init() {}

    #if DEBUG
    public func configureForPreview(serverURL: String?, username: String = "y") {
        if let serverURL {
            authBundle = MobileAuthBundle(
                serverUrl: serverURL,
                accessToken: "preview-token",
                refreshToken: "preview-refresh",
                expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970),
                serverPublicKey: "",
                user: MeshUserInfo(id: "u1", username: username, role: "admin", maxNodes: 20, relayKbpsCap: 4096),
                status: MeshDaemonStatus(running: true, signalConnected: true, peers: [])
            )
            daemonStatus = authBundle?.status ?? MeshDaemonStatus()
        } else {
            authBundle = nil
            daemonStatus = MeshDaemonStatus()
        }
    }
    #endif

    public func restoreCachedBundle() {
        guard authBundle == nil,
              let data = MobileKeychainStore.shared.readAuthBundleData(),
              let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: data) else {
            return
        }
        authBundle = savedBundle
        if let st = savedBundle.status {
            daemonStatus = st
        }
    }

    public func persistAuthBundle(_ bundle: MobileAuthBundle) {
        if let encoded = try? MeshJSON.makeEncoder().encode(bundle) {
            try? MobileKeychainStore.shared.saveAuthBundleData(encoded)
        }
    }

    public func updateBundle(_ bundle: MobileAuthBundle) {
        authBundle = bundle
        if let st = bundle.status {
            daemonStatus = st
        }
        persistAuthBundle(bundle)
    }

    public func restoreSessionOnLaunch() async throws -> MobileAuthBundle? {
        guard let saved = authBundle else { return nil }
        let restored = try await MobileBridgeClient.shared.restoreSession(saved)
        updateBundle(restored)
        return restored
    }

    public func refreshAccessToken() async -> String? {
        guard let refreshed = try? await MobileBridgeClient.shared.refreshToken() else {
            return nil
        }
        updateBundle(refreshed)
        return refreshed.accessToken
    }

    public func cancelTOTPChallenge() {
        isTOTPChallengePresented = false
        totpErrorMessage = ""
    }

    @discardableResult
    public func loginOrRegister(
        isRegister: Bool,
        serverURL: String,
        username: String,
        password: String,
        totpCode: String? = nil
    ) async -> MobileAuthBundle? {
        let isStepTwo = (totpCode != nil)
        if isStepTwo {
            totpErrorMessage = ""
        } else {
            authErrorMessage = ""
            totpErrorMessage = ""
        }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let devName = UIDevice.current.name
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = MobileBridgeClient.sanitizePassword(password)
        do {
            let bundle: MobileAuthBundle
            if isRegister {
                bundle = try await MobileBridgeClient.shared.register(
                    serverURL: serverURL,
                    username: cleanUsername,
                    password: cleanPassword,
                    deviceName: devName
                )
            } else {
                bundle = try await MobileBridgeClient.shared.login(
                    serverURL: serverURL,
                    username: cleanUsername,
                    password: cleanPassword,
                    totpCode: totpCode,
                    deviceName: devName
                )
            }
            isTOTPChallengePresented = false
            totpErrorMessage = ""
            authErrorMessage = ""
            updateBundle(bundle)
            return bundle
        } catch MobileBridgeError.totpRequired where !isStepTwo && !isRegister {
            isTOTPChallengePresented = true
            totpErrorMessage = ""
            authErrorMessage = ""
            return nil
        } catch {
            if isStepTwo {
                isTOTPChallengePresented = true
                totpErrorMessage = error.localizedDescription
            } else {
                authErrorMessage = error.localizedDescription
            }
            return nil
        }
    }

    public func logout(apiClient: MobileServerAPIClient, pushCoordinator: PushNotificationCoordinator) async {
        if let bundle = authBundle, !pushCoordinator.deviceTokenHex.isEmpty {
            try? await apiClient.unregisterPushToken(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                deviceToken: pushCoordinator.deviceTokenHex
            )
        }
        _ = try? await MobileBridgeClient.shared.logout()
        MobileKeychainStore.shared.clearAuthBundle()
        authBundle = nil
        daemonStatus = MeshDaemonStatus()
        isTOTPChallengePresented = false
        totpErrorMessage = ""
        authErrorMessage = ""
        pushCoordinator.markTokenUploaded(false)
    }

    public func refreshMeshPeers() async {
        if let st = try? await MobileBridgeClient.shared.refreshPeers() {
            daemonStatus = st
        }
    }

    public func redeemShareCode(_ code: String, serverURL: String = "") async throws -> MeshShareGrantInfo {
        let grant = try await MobileBridgeClient.shared.redeemShare(serverURL: serverURL, code: code)
        await refreshMeshPeers()
        return grant
    }

    public func refreshTrustedHostKeys() async {
        trustedHostKeys = await MobileBridgeClient.shared.listTrustedHostKeys()
    }

    public func resetTrustedHostKey(_ scopeKey: String) async {
        try? await MobileBridgeClient.shared.resetTrustedHostKey(scopeKey: scopeKey)
        await refreshTrustedHostKeys()
    }

    public func uploadPushTokenIfLoggedIn(
        hex: String,
        apiClient: MobileServerAPIClient,
        pushCoordinator: PushNotificationCoordinator
    ) async {
        guard let bundle = authBundle, !hex.isEmpty else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sshmon.ios"
        let req = MobilePushTokenRequest(
            deviceToken: hex,
            bundleId: bundleID,
            platform: "ios",
            environment: env,
            deviceName: UIDevice.current.name
        )
        do {
            try await apiClient.registerPushToken(serverURL: bundle.serverUrl, accessToken: bundle.accessToken, payload: req)
            pushCoordinator.markTokenUploaded(true)
        } catch {
            pushCoordinator.markTokenUploaded(false, error: error.localizedDescription)
        }
    }
}
