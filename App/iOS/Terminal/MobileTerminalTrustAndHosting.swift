import Foundation
import os
import SSHMonCore
import SSHMonShared
import SwiftTerm
import UIKit

/// Platform effect boundary consumed by `MobileTerminalSessionController` and
/// `MobileTerminalSessionCoreBridge` (clipboard, external URLs, notifications,
/// open-failure reporting, and system power/lifecycle state).
@MainActor
public protocol MobileTerminalPlatformAdapting: AnyObject {
    func readClipboardText() -> String?
    func writeClipboardText(_ text: String)
    func openExternalURL(_ url: URL)
    func deliverNotification(
        session: MobileTerminalSessionController,
        title: String,
        body: String,
        isApprovalRequired: Bool
    )
    func reportOpenFailure(_ error: AirTTYConnError, host: String, username: String, owner: UUID)
    func isLowPowerModeEnabled() -> Bool
    func isAppActive() -> Bool
    func scheduleMainOneShot(
        after delay: Duration,
        handler: @escaping @MainActor () -> Void
    ) -> @Sendable () -> Void
}

/// Production iOS platform adapter wired to UIKit, `MobileLifecycleCoordinator`,
/// and `AirTTYConnectionPresentation`.
@MainActor
public final class LiveMobileTerminalPlatformAdapter: MobileTerminalPlatformAdapting {
    nonisolated public init() {}

    public func readClipboardText() -> String? { UIPasteboard.general.string }
    public func writeClipboardText(_ text: String) { UIPasteboard.general.string = text }
    public func openExternalURL(_ url: URL) { UIApplication.shared.open(url) }

    public func deliverNotification(
        session: MobileTerminalSessionController,
        title: String,
        body: String,
        isApprovalRequired: Bool
    ) {
        MobileLifecycleCoordinator.shared.notifySessionEventIfNeeded(
            session: session,
            title: title,
            body: body,
            isApprovalRequired: isApprovalRequired
        )
    }

    public func reportOpenFailure(_ error: AirTTYConnError, host: String, username: String, owner: UUID) {
        AirTTYConnectionPresentation.shared.reportOpenFailure(
            error, host: host, username: username, owner: owner
        )
    }

    public func isLowPowerModeEnabled() -> Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    public func isAppActive() -> Bool { UIApplication.shared.applicationState != .background }

    public func scheduleMainOneShot(
        after delay: Duration,
        handler: @escaping @MainActor () -> Void
    ) -> @Sendable () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let state = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: timer)
        let clamped = delay < .zero ? .zero : delay
        let components = clamped.components
        let ms = max(0, components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
        timer.schedule(
            deadline: .now() + .milliseconds(Int(min(ms, Int64(Int.max)))),
            leeway: .milliseconds(50)
        )
        timer.setEventHandler {
            let active = state.withLock { current -> DispatchSourceTimer? in
                let existing = current
                current = nil
                return existing
            }
            guard let active else { return }
            active.cancel()
            MainActor.assumeIsolated { handler() }
        }
        timer.resume()
        return {
            let active = state.withLock { current -> DispatchSourceTimer? in
                let existing = current
                current = nil
                return existing
            }
            active?.cancel()
        }
    }
}

/// Workspace-level routing delegate (implemented by `TerminalStore` in 06C-D) for
/// workspace shortcuts, split broadcast input, and lifecycle/activity transitions.
@MainActor
public protocol MobileTerminalSessionWorkspaceDelegate: AnyObject {
    func session(
        _ session: MobileTerminalSessionController,
        didTriggerWorkspaceShortcut shortcut: MobileTerminalHostShortcut
    )
    func session(
        _ session: MobileTerminalSessionController,
        didSendBroadcastInput input: TerminalInput
    )
    func directoryActions(for sessionID: UUID) -> Set<TerminalSessionAction>
    func sessionDidAttach(_ session: MobileTerminalSessionController)
    func sessionDidChangeLifecycleOrActivity(_ session: MobileTerminalSessionController)
}

/// iOS hosting capability resolver bound strictly to the verified connection target and attached route
/// (P2-00 §13.9.1). iOS runs Go SSHCore/Mesh in-process (`AirTTYInProcessRuntime`) and never hosts a
/// local `netd` daemon:
/// - Only `peerService == .peer` with a non-empty `peerNodeID` (and attached `.netd`/`.peer` route + PTY ID)
///   resolves to `.peerDaemon(nodeID:)`.
/// - Direct SSH, jump chains, `.hostSSH`, and `.subnet` resolve to `.inProcess` (saved with `ptySessionID = nil`).
/// - `local == true` or mismatched/unverifiable peer attachments fail closed to `.unknown`.
public struct MobileHostingResolver: TerminalHostingResolver, Sendable, Equatable {
    public let targetHosting: TerminalHosting

    public init(target: AirTTYConnectionTarget) {
        self.targetHosting = Self.resolveTargetHosting(for: target)
    }

    public init(hosting: TerminalHosting) {
        self.targetHosting = hosting
    }

    public static func resolveTargetHosting(for target: AirTTYConnectionTarget) -> TerminalHosting {
        guard !target.local else { return .unknown }
        if target.peerService == .peer {
            let trimmedNodeID = (target.peerNodeID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedNodeID.isEmpty ? .unknown : .peerDaemon(nodeID: trimmedNodeID)
        }
        return .inProcess
    }

    public func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting {
        switch targetHosting {
        case .peerDaemon(let nodeID):
            guard attachment.route.engine == .netd,
                  attachment.route.peerService == .peer,
                  let ptyID = attachment.ptySessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ptyID.isEmpty else {
                return .unknown
            }
            return .peerDaemon(nodeID: nodeID)
        case .inProcess:
            guard attachment.route.kind != .local,
                  attachment.route.engine != .netd,
                  attachment.route.peerService != .peer else {
                return .unknown
            }
            return .inProcess
        case .localDaemon, .unknown:
            return .unknown
        }
    }
}

/// Verified iOS account and self-node trust context backing `TerminalCheckpointContext` creation
/// (P2-00 §13.9.1, Q5). Unauthenticated, guest, or incomplete identities fail closed (`nil`) so
/// checkpoints are neither read nor written while still permitting explicit `.new` connections.
public struct MobileTerminalTrustContext: Sendable {
    public let accountID: String
    public let selfNodeID: String
    public let login: CheckpointLogin

    public init(accountID: String, selfNodeID: String, login: CheckpointLogin) {
        self.accountID = accountID
        self.selfNodeID = selfNodeID
        self.login = login
    }

    public static func defaultCheckpointDirectoryURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AirTTY", isDirectory: true)
            .appendingPathComponent("terminal-checkpoints", isDirectory: true)
    }

    /// Normalizes a server URL to `<scheme>://<host>[:<non-default-port>]` so identical user IDs
    /// on distinct servers never collide in the checkpoint namespace (§13.9.1).
    public static func canonicalServerOrigin(from rawServerURL: String) -> String? {
        let trimmed = rawServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              components.user == nil,
              components.password == nil,
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard !host.isEmpty else { return nil }
        if let port = components.port {
            guard (1...65535).contains(port) else { return nil }
            let isDefaultPort = (rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)
            return isDefaultPort ? "\(rawScheme)://\(host)" : "\(rawScheme)://\(host):\(port)"
        }
        return "\(rawScheme)://\(host)"
    }

    public static func makeAccountID(serverURL: String, userID: String) -> String? {
        guard let origin = canonicalServerOrigin(from: serverURL) else { return nil }
        let cleanUser = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty,
              !cleanUser.contains("|"),
              !cleanUser.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        return "\(origin)|\(cleanUser)"
    }

    /// Extracts the verified local node identifier strictly from a live logged-in daemon status.
    /// Never falls back to cached auth bundles or on-disk `identity.json`.
    public static func verifiedSelfNodeID(from daemonStatus: MeshDaemonStatus) -> String? {
        let trimmed = daemonStatus.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        return trimmed
    }

    /// Derives checkpoint trust strictly fail-closed from the App's single verified login state:
    /// requires `isLiveVerified == true` (rejecting Keychain-cached bundles loaded before live daemon
    /// verification), not authenticating/switching accounts, a non-nil `authBundle` with non-empty
    /// access token, a live `daemonStatus` with `running == true && loggedIn == true` (never falling
    /// back to cached `authBundle.status` or disk `identity.json`), matching canonical `(serverOrigin, userID)`
    /// between `authBundle` and `daemonStatus`, and a verified non-empty `daemonStatus.selfNodeId`.
    public static func make(
        authBundle: MobileAuthBundle?,
        daemonStatus: MeshDaemonStatus?,
        isLiveVerified: Bool,
        isAuthenticating: Bool = false,
        store: TerminalCheckpointStore
    ) -> MobileTerminalTrustContext? {
        guard isLiveVerified,
              !isAuthenticating,
              let authBundle,
              let daemonStatus,
              daemonStatus.running,
              daemonStatus.loggedIn,
              !authBundle.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let bundleAccountID = makeAccountID(serverURL: authBundle.serverUrl, userID: authBundle.user.id),
              let statusUserID = daemonStatus.user?.id,
              let statusAccountID = makeAccountID(serverURL: daemonStatus.serverUrl, userID: statusUserID),
              statusAccountID == bundleAccountID,
              let selfNodeID = verifiedSelfNodeID(from: daemonStatus),
              let login = store.signIn(account: statusAccountID) else {
            return nil
        }
        return MobileTerminalTrustContext(accountID: statusAccountID, selfNodeID: selfNodeID, login: login)
    }

    /// Single derivation path for `TerminalCheckpointContext`, bound strictly to the actual connection
    /// `target` (for both fresh opens and checkpoint restoration).
    /// Returns `nil` for `.unknown` or unsupported `.localDaemon` targets.
    public func checkpointContext(
        for target: AirTTYConnectionTarget,
        policy: TerminalCheckpointContext.Policy = .persist
    ) -> TerminalCheckpointContext? {
        switch MobileHostingResolver.resolveTargetHosting(for: target) {
        case .peerDaemon(let nodeID):
            return TerminalCheckpointContext(login: login, hostNodeID: nodeID, serverID: target.serverID, policy: policy)
        case .inProcess:
            return TerminalCheckpointContext(login: login, hostNodeID: selfNodeID, serverID: target.serverID, policy: policy)
        case .localDaemon, .unknown:
            return nil
        }
    }
}
