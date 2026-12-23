import Foundation
import Observation
import SSHMonCore

/// Resolves macOS terminal hosting identity (`localDaemon`, `peerDaemon`, `inProcess`, `unknown`)
/// based on the build track (`SSHMON_MAS`), daemon mode, and verified connection target (`P2-00` §13.9.1).
struct MacTerminalHostingResolver: TerminalHostingResolver {
    let isDirectDaemon: Bool
    let expectedPeerNodeID: String?
    let isLocalTarget: Bool

    init(
        isDirectDaemon: Bool,
        expectedPeerNodeID: String? = nil,
        isLocalTarget: Bool = false
    ) {
        self.isDirectDaemon = isDirectDaemon
        let trimmed = expectedPeerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.expectedPeerNodeID = (trimmed?.isEmpty == false) ? trimmed : nil
        self.isLocalTarget = isLocalTarget
    }

    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting {
        if let peerNodeID = expectedPeerNodeID {
            guard attachment.ptySessionID != nil else { return .unknown }
            return .peerDaemon(nodeID: peerNodeID)
        }
        #if SSHMON_MAS
        if isLocalTarget {
            return .unknown
        }
        return .inProcess
        #else
        if isDirectDaemon {
            guard attachment.ptySessionID != nil else { return .inProcess }
            return .localDaemon
        }
        return isLocalTarget ? .unknown : .inProcess
        #endif
    }
}

/// Single owner of verified account identity, `CheckpointLogin`, and `TerminalCheckpointContext`
/// on macOS (`P2-00` §6.3, §13.9.1; `P2-05C.plan.md` §2.2(5)).
///
/// Guarantees:
/// - `verifiedAccountID` combines normalized server origin (`scheme://host[:port]`) and non-empty
///   `user.id` (`"\(origin)|\(userID)"`) so distinct servers never share checkpoints.
/// - Unlogged-in, unverified, or Demo states never produce a `CheckpointLogin` or write checkpoints.
/// - Account logout / switch yields the previous `CheckpointLogin` so callers synchronously seal
///   rendering and call `checkpointStore.removeAll(for: previousLogin)`.
@MainActor
@Observable
final class MacTrustedIdentityProvider {
    struct Transition: Sendable {
        let revokedLogin: CheckpointLogin?
        let revokedAccountID: String?
        let activatedLogin: CheckpointLogin?
        let activatedAccountID: String?
        let currentLogin: CheckpointLogin?
        let currentAccountID: String?
    }

    @ObservationIgnored let checkpointStore: TerminalCheckpointStore
    private(set) var activeLogin: CheckpointLogin?
    private(set) var activeAccountID: String?
    private(set) var selfNodeID: String?
    @ObservationIgnored private let isDemo: Bool

    init(checkpointStore: TerminalCheckpointStore, isDemo: Bool) {
        self.checkpointStore = checkpointStore
        self.isDemo = isDemo
    }

    /// Normalizes a server URL string into a canonical origin (`scheme://host` or `scheme://host:port`
    /// with default ports stripped) so two accounts with identical `userID` on different servers are isolated.
    static func normalizedServerOrigin(from rawServerURL: String) -> String? {
        let trimmed = rawServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
              let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : (scheme == "http" ? 80 : nil)
        if let port = components.port, port != defaultPort {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Produces the verified account key (`"\(origin)|\(userID)"`) only when logged in with
    /// non-empty server origin and non-empty user ID.
    static func verifiedAccountID(from status: MeshDaemonStatus) -> String? {
        guard status.loggedIn,
              let origin = normalizedServerOrigin(from: status.serverUrl),
              let rawUserID = status.user?.id.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawUserID.isEmpty else {
            return nil
        }
        return "\(origin)|\(rawUserID)"
    }

    /// Synchronizes current verified identity against `MeshDaemonStatus`.
    /// When the verified account changes or logs out, `revokedLogin` contains the prior login token
    /// so the caller can synchronously revoke rendering and call `checkpointStore.removeAll(for:)`.
    @discardableResult
    func sync(status: MeshDaemonStatus) -> Transition {
        guard !isDemo else {
            return Transition(
                revokedLogin: nil,
                revokedAccountID: nil,
                activatedLogin: nil,
                activatedAccountID: nil,
                currentLogin: nil,
                currentAccountID: nil
            )
        }
        let nextAccountID = Self.verifiedAccountID(from: status)
        let trimmedNodeID = status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        selfNodeID = trimmedNodeID.isEmpty ? nil : trimmedNodeID

        guard nextAccountID != activeAccountID else {
            return Transition(
                revokedLogin: nil,
                revokedAccountID: nil,
                activatedLogin: nil,
                activatedAccountID: nil,
                currentLogin: activeLogin,
                currentAccountID: activeAccountID
            )
        }

        let previousLogin = activeLogin
        let previousAccountID = activeAccountID
        activeAccountID = nextAccountID
        activeLogin = nextAccountID.flatMap { checkpointStore.signIn(account: $0) }
        return Transition(
            revokedLogin: previousLogin,
            revokedAccountID: previousAccountID,
            activatedLogin: activeLogin,
            activatedAccountID: (activeLogin != nil) ? activeAccountID : nil,
            currentLogin: activeLogin,
            currentAccountID: activeAccountID
        )
    }

    /// Explicitly revokes the active account (e.g. immediately when logout starts) and returns
    /// the revoked login token so callers can synchronously clear sessions and checkpoints.
    @discardableResult
    func revokeActiveAccount() -> (login: CheckpointLogin, accountID: String)? {
        guard let login = activeLogin, let accountID = activeAccountID else {
            activeLogin = nil
            activeAccountID = nil
            return nil
        }
        activeLogin = nil
        activeAccountID = nil
        return (login, accountID)
    }

    /// Builds a verified `TerminalCheckpointContext` for `hostNodeID`, returning `nil` when unverified.
    func checkpointContext(
        hostNodeID: String?,
        serverID: String? = nil,
        policy: TerminalCheckpointContext.Policy = .persist
    ) -> TerminalCheckpointContext? {
        guard !isDemo,
              let login = activeLogin,
              let rawNode = hostNodeID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawNode.isEmpty else {
            return nil
        }
        return TerminalCheckpointContext(login: login, hostNodeID: rawNode, serverID: serverID, policy: policy)
    }

    /// Builds a verified `TerminalCheckpointContext` for a remote or local server target.
    func checkpointContext(
        for server: ServerDefinition,
        policy: TerminalCheckpointContext.Policy = .persist
    ) -> TerminalCheckpointContext? {
        let hostNodeID: String?
        if server.isPeerSelfHost, let peerID = server.peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines), !peerID.isEmpty {
            hostNodeID = peerID
        } else {
            hostNodeID = selfNodeID
        }
        return checkpointContext(hostNodeID: hostNodeID, serverID: server.id.uuidString, policy: policy)
    }

    /// Builds a verified `TerminalCheckpointContext` for local `This Mac` sessions.
    func localCheckpointContext(
        policy: TerminalCheckpointContext.Policy = .persist
    ) -> TerminalCheckpointContext? {
        checkpointContext(hostNodeID: selfNodeID, policy: policy)
    }

    func hostingResolver(for server: ServerDefinition, isDirectDaemon: Bool) -> MacTerminalHostingResolver {
        let isLocal = (server.id == WorkbenchNodeItem.localMacNodeID)
        let peerID = server.isPeerSelfHost ? server.peerNodeID : nil
        return MacTerminalHostingResolver(
            isDirectDaemon: isDirectDaemon && !isDemo,
            expectedPeerNodeID: peerID,
            isLocalTarget: isLocal
        )
    }
}
