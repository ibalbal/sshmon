import SSHMonCore
import Foundation
import Observation
import SSHMonShared

/// Assembles `WatchCatalog`, manages scoped Watch read-only tokens, and invokes `WatchLink`.
@Observable
@MainActor
public final class WatchBridge {
    private final class OnceGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var bufferedValue: T?
        private var hasResolved = false

        func resolve(_ value: T) -> Bool {
            lock.lock()
            if hasResolved {
                lock.unlock()
                return false
            }
            hasResolved = true
            if let cont = continuation {
                continuation = nil
                lock.unlock()
                cont.resume(returning: value)
            } else {
                bufferedValue = value
                lock.unlock()
            }
            return true
        }

        func wait() async -> T {
            await withCheckedContinuation { cont in
                lock.lock()
                if let value = bufferedValue {
                    bufferedValue = nil
                    lock.unlock()
                    cont.resume(returning: value)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    private let link: WatchLink
    private let apiClient: MobileServerAPIClient
    private weak var authStore: AuthStore?
    private weak var fleetStore: FleetStore?

    public init(
        link: WatchLink = .shared,
        apiClient: MobileServerAPIClient,
        authStore: AuthStore,
        fleetStore: FleetStore
    ) {
        self.link = link
        self.apiClient = apiClient
        self.authStore = authStore
        self.fleetStore = fleetStore

        link.onWatchPullRequest = { [weak self] in
            guard let self else { return Self.headlessPullFallback() }
            return await self.handleWatchPullRequest()
        }
    }

    public func publishCurrentCatalog(userInitiated: Bool = false, forceComplicationPush: Bool = false) {
        guard let authStore, let fleetStore else { return }
        guard authStore.authBundle != nil || !fleetStore.localServers.isEmpty else { return }

        let catalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
        guard catalog.isValid else { return }
        MobileAppGroupCache.saveCatalog(catalog)

        if let bundle = authStore.authBundle {
            Task {
                _ = await ensureWatchTokenAndPush(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken,
                    catalog: catalog,
                    authState: .authenticated,
                    userInitiated: userInitiated,
                    forceComplicationPush: forceComplicationPush
                )
            }
        } else {
            clearWatchTokenIfPresent()
            Task {
                _ = await link.pushToWatch(
                    serverURL: "",
                    watchToken: "",
                    catalog: catalog,
                    explicitClear: false,
                    authState: .localOnly,
                    userInitiated: userInitiated,
                    forceComplicationPush: forceComplicationPush
                )
            }
        }
    }

    public func pushSnapshotNow() async -> WatchPushOutcome {
        guard let authStore, let fleetStore else {
            return .failed("应用状态尚未就绪。")
        }
        if authStore.authBundle == nil {
            authStore.restoreCachedBundle()
            fleetStore.restoreCachedCloudHosts(hasAuth: authStore.authBundle != nil)
        }
        if authStore.authBundle == nil && fleetStore.localServers.isEmpty {
            return .notConfiguredOnPhone("请先登录组网账号或添加本地 SSH 主机后再推送至手表。")
        }

        await fleetStore.refreshSnapshotsOnce(authStore: authStore, apiClient: apiClient)
        let catalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
        if catalog.isValid {
            MobileAppGroupCache.saveCatalog(catalog)
        }

        if let bundle = authStore.authBundle {
            return await ensureWatchTokenAndPush(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                catalog: catalog,
                authState: .authenticated,
                userInitiated: true,
                forceComplicationPush: true
            )
        } else {
            clearWatchTokenIfPresent()
            return await link.pushToWatch(
                serverURL: "",
                watchToken: "",
                catalog: catalog,
                explicitClear: false,
                authState: .localOnly,
                userInitiated: true,
                forceComplicationPush: true
            )
        }
    }

    @discardableResult
    public func ensureWatchTokenAndPush(
        serverURL: String,
        accessToken: String,
        catalog: WatchCatalog,
        authState: WatchPhoneAuthState = .authenticated,
        userInitiated: Bool = false,
        forceComplicationPush: Bool = false
    ) async -> WatchPushOutcome {
        var watchToken = readValidWatchToken()
        var tokenFetchError: String?

        if !serverURL.isEmpty && !accessToken.isEmpty && watchToken.isEmpty {
            do {
                let resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: accessToken)
                watchToken = resp.token
                try? MobileKeychainStore.shared.saveWatchToken(watchToken)
                link.refreshCachedTokenDisplay()
            } catch MobileAPIError.unauthorized {
                if let refreshed = await authStore?.refreshAccessToken(), !refreshed.isEmpty {
                    do {
                        let resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: refreshed)
                        watchToken = resp.token
                        try? MobileKeychainStore.shared.saveWatchToken(watchToken)
                        link.refreshCachedTokenDisplay()
                    } catch {
                        tokenFetchError = Self.friendlyTokenError(error)
                    }
                } else {
                    tokenFetchError = "登录凭证已过期，无法签发手表只读令牌，请重新登录。"
                }
            } catch {
                tokenFetchError = Self.friendlyTokenError(error)
            }
            if let tokenFetchError {
                link.recordSyncError(tokenFetchError)
            }
        }

        let outcome = await link.pushToWatch(
            serverURL: serverURL,
            watchToken: watchToken,
            catalog: catalog,
            explicitClear: false,
            authState: authState,
            userInitiated: userInitiated,
            forceComplicationPush: forceComplicationPush
        )
        if let tokenFetchError, link.lastSyncError.isEmpty {
            link.recordSyncError(tokenFetchError)
        }
        return outcome
    }

    @discardableResult
    public func rotateWatchToken() async throws -> WatchPushOutcome {
        guard let authStore, let fleetStore, let initialBundle = authStore.authBundle else {
            throw MobileAPIError.unauthorized
        }
        var activeToken = initialBundle.accessToken
        let serverURL = initialBundle.serverUrl

        do {
            try await apiClient.revokeWatchToken(serverURL: serverURL, accessToken: activeToken)
        } catch MobileAPIError.unauthorized {
            if let refreshed = await authStore.refreshAccessToken(), !refreshed.isEmpty {
                activeToken = refreshed
                try? await apiClient.revokeWatchToken(serverURL: serverURL, accessToken: activeToken)
            }
        } catch {}

        let resp: MobileWatchTokenResponse
        do {
            resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: activeToken)
        } catch MobileAPIError.unauthorized {
            guard let refreshed = await authStore.refreshAccessToken(), !refreshed.isEmpty else {
                throw MobileAPIError.unauthorized
            }
            activeToken = refreshed
            resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: activeToken)
        }

        try MobileKeychainStore.shared.saveWatchToken(resp.token)
        link.refreshCachedTokenDisplay()
        let catalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
        return await link.pushToWatch(
            serverURL: authStore.authBundle?.serverUrl ?? serverURL,
            watchToken: resp.token,
            catalog: catalog,
            explicitClear: false,
            authState: .authenticated,
            userInitiated: true,
            forceComplicationPush: true
        )
    }

    @discardableResult
    public func pushLoggedOutClear() async -> WatchPushOutcome {
        MobileKeychainStore.shared.clearWatchToken()
        link.refreshCachedTokenDisplay()
        link.resetPushThrottle()
        return await link.pushToWatch(
            serverURL: "",
            watchToken: "",
            catalog: WatchCatalog(hosts: []),
            explicitClear: true,
            authState: .unauthenticated,
            userInitiated: true,
            forceComplicationPush: true
        )
    }

    private func handleWatchPullRequest() async -> WatchPullResponseData {
        guard let authStore, let fleetStore else {
            return await Self.headlessPullFallbackAsync()
        }
        if authStore.authBundle == nil {
            authStore.restoreCachedBundle()
            fleetStore.restoreCachedCloudHosts(hasAuth: authStore.authBundle != nil)
        }
        if authStore.authBundle == nil && fleetStore.localServers.isEmpty {
            return WatchPullResponseData(serverURL: "", watchToken: "", catalog: WatchCatalog(hosts: []), authState: .unauthenticated)
        }
        guard let bundle = authStore.authBundle else {
            clearWatchTokenIfPresent()
            let localCatalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
            return WatchPullResponseData(serverURL: "", watchToken: "", catalog: localCatalog, authState: .localOnly)
        }

        var watchToken = readValidWatchToken()
        if watchToken.isEmpty && !bundle.serverUrl.isEmpty && !bundle.accessToken.isEmpty {
            let tokenGate = OnceGate<String>()
            let tokenTimeout = Task.detached {
                try? await Task.sleep(for: .milliseconds(2000))
                _ = tokenGate.resolve("")
            }
            Task { @MainActor [weak self] in
                guard let self, let authStore = self.authStore, let fleetStore = self.fleetStore else {
                    tokenTimeout.cancel()
                    _ = tokenGate.resolve("")
                    return
                }
                var issued = ""
                if let resp = try? await self.apiClient.createOrFetchWatchToken(serverURL: bundle.serverUrl, accessToken: bundle.accessToken) {
                    issued = resp.token
                } else if let refreshed = await authStore.refreshAccessToken(),
                          let latestURL = authStore.authBundle?.serverUrl,
                          let resp = try? await self.apiClient.createOrFetchWatchToken(serverURL: latestURL, accessToken: refreshed) {
                    issued = resp.token
                }
                if !issued.isEmpty {
                    try? MobileKeychainStore.shared.saveWatchToken(issued)
                    self.link.refreshCachedTokenDisplay()
                }
                tokenTimeout.cancel()
                let onTime = tokenGate.resolve(issued)
                if !onTime, !issued.isEmpty, let latestBundle = authStore.authBundle {
                    let catalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
                    _ = await self.link.pushToWatch(
                        serverURL: latestBundle.serverUrl,
                        watchToken: issued,
                        catalog: catalog,
                        authState: .authenticated,
                        userInitiated: true
                    )
                }
            }
            watchToken = await tokenGate.wait()
        }

        let refreshGate = OnceGate<Bool>()
        let refreshTimeout = Task.detached {
            try? await Task.sleep(for: .milliseconds(2200))
            _ = refreshGate.resolve(false)
        }
        Task { @MainActor [weak self] in
            guard let self, let authStore = self.authStore, let fleetStore = self.fleetStore else {
                refreshTimeout.cancel()
                _ = refreshGate.resolve(false)
                return
            }
            await fleetStore.refreshSnapshotsOnce(authStore: authStore, apiClient: self.apiClient)
            refreshTimeout.cancel()
            let onTime = refreshGate.resolve(true)
            if !onTime, let latestBundle = authStore.authBundle {
                let catalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
                _ = await self.link.pushToWatch(
                    serverURL: latestBundle.serverUrl,
                    watchToken: self.readValidWatchToken(),
                    catalog: catalog,
                    authState: .authenticated,
                    userInitiated: true
                )
            }
        }
        _ = await refreshGate.wait()

        let finalURL = authStore.authBundle?.serverUrl ?? bundle.serverUrl
        let finalToken = watchToken.isEmpty ? readValidWatchToken() : watchToken
        let finalCatalog = WatchCatalog(hosts: Array(fleetStore.realMergedHosts.prefix(128)))
        return WatchPullResponseData(serverURL: finalURL, watchToken: finalToken, catalog: finalCatalog, authState: .authenticated)
    }

    private static func friendlyTokenError(_ error: any Error) -> String {
        if let apiError = error as? MobileAPIError, let desc = apiError.errorDescription, !desc.isEmpty {
            return desc
        }
        if let mapped = MobileAPIError.fromTransportError(error), let desc = mapped.errorDescription, !desc.isEmpty {
            return desc
        }
        return "获取手表只读令牌失败，请稍后重试。"
    }

    private func readValidWatchToken() -> String {
        let token = MobileKeychainStore.shared.readWatchToken()
        return WatchSyncContract.isValidWatchToken(token) ? token : ""
    }

    private func clearWatchTokenIfPresent() {
        if !MobileKeychainStore.shared.readWatchToken().isEmpty {
            MobileKeychainStore.shared.clearWatchToken()
            link.refreshCachedTokenDisplay()
        }
    }

    public static func headlessPullFallback() -> WatchPullResponseData {
        if let authData = MobileKeychainStore.shared.readAuthBundleData(),
           let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: authData) {
            let rawToken = MobileKeychainStore.shared.readWatchToken()
            let token = WatchSyncContract.isValidWatchToken(rawToken) ? rawToken : ""
            let catalog = MobileAppGroupCache.loadCatalog() ?? WatchCatalog(hosts: [])
            return WatchPullResponseData(serverURL: savedBundle.serverUrl, watchToken: token, catalog: catalog, authState: .authenticated)
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let srvURL = appSupport.appendingPathComponent("SSHMonIOSConfigs", isDirectory: true).appendingPathComponent("servers.json")
            if let data = try? Data(contentsOf: srvURL),
               let localServers = try? JSONDecoder().decode([ServerDefinition].self, from: data),
               !localServers.isEmpty {
                let fallbackHosts = Array(localServers.prefix(128)).map {
                    HostSnapshot(hostID: $0.id, name: $0.displayName, status: .disconnected, sampledAt: nil)
                }
                let catalog = MobileAppGroupCache.loadCatalog() ?? WatchCatalog(hosts: fallbackHosts)
                return WatchPullResponseData(serverURL: "", watchToken: "", catalog: catalog, authState: .localOnly)
            }
        }
        return WatchPullResponseData(serverURL: "", watchToken: "", catalog: WatchCatalog(hosts: []), authState: .unauthenticated)
    }

    public static func headlessPullFallbackAsync() async -> WatchPullResponseData {
        var result = headlessPullFallback()
        if result.authState == .authenticated && result.watchToken.isEmpty,
           let authData = MobileKeychainStore.shared.readAuthBundleData(),
           let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: authData),
           !savedBundle.serverUrl.isEmpty && !savedBundle.accessToken.isEmpty {
            let api = MobileServerAPIClient()
            if let resp = try? await api.createOrFetchWatchToken(serverURL: savedBundle.serverUrl, accessToken: savedBundle.accessToken) {
                result.watchToken = resp.token
                try? MobileKeychainStore.shared.saveWatchToken(resp.token)
                WatchLink.shared.refreshCachedTokenDisplay()
            }
        }
        return result
    }
}
