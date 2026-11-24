import Foundation
import UIKit

@MainActor
public final class AuthStore: ObservableObject {
    @Published public private(set) var authBundle: MobileAuthBundle?
    @Published public private(set) var daemonStatus: MeshDaemonStatus = MeshDaemonStatus()
    @Published public private(set) var isAuthenticating: Bool = false
    @Published public var authErrorMessage: String = ""
    @Published public private(set) var trustedHostKeys: [MobileTrustedHostKey] = []

    public init() {}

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

    @discardableResult
    public func loginOrRegister(
        isRegister: Bool,
        serverURL: String,
        username: String,
        password: String
    ) async -> MobileAuthBundle? {
        authErrorMessage = ""
        isAuthenticating = true
        defer { isAuthenticating = false }

        let devName = UIDevice.current.name
        do {
            let bundle: MobileAuthBundle
            if isRegister {
                bundle = try await MobileBridgeClient.shared.register(
                    serverURL: serverURL, username: username, password: password, deviceName: devName
                )
            } else {
                bundle = try await MobileBridgeClient.shared.login(
                    serverURL: serverURL, username: username, password: password, deviceName: devName
                )
            }
            updateBundle(bundle)
            return bundle
        } catch {
            authErrorMessage = error.localizedDescription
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
