import Foundation
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    /// The intent belongs to one submission, including the account and
    /// server observed before the daemon availability check.
    struct AuthenticationSubmission {
        let isRegister: Bool
        let serverURL: String
        let username: String
        let password: String
        let totpCode: String
        let deviceName: String
        let origin: TOTPChallengeOrigin
        let inTwoFactorModal: Bool
        let expectedTOTPContext: PendingTOTPContext?
        let baselineStatus: MeshDaemonStatus
        let generation: UInt64

        @MainActor
        func isCurrent(in controller: MeshDaemonController) -> Bool {
            guard !Task.isCancelled,
                  !controller.isShuttingDown,
                  controller.totpChallengeGeneration == generation else {
                return false
            }
            guard let currentServer = MeshShareLinkParser.validateServerURL(controller.serverURLInput),
                  MeshDaemonController.isSameServerURL(currentServer, serverURL) else {
                return false
            }
            if inTwoFactorModal {
                guard controller.isTOTPModalPresented else { return false }
                if let expectedTOTPContext, controller.pendingTOTPContext != expectedTOTPContext {
                    return false
                }
            }
            return true
        }

        func matchesBaselineAccount(_ current: MeshDaemonStatus) -> Bool {
            guard baselineStatus.loggedIn == current.loggedIn else {
                return false
            }
            guard baselineStatus.loggedIn else {
                return true
            }
            return MeshDaemonController.sameLoggedInAccount(baselineStatus, current)
        }

        func matchesPostSendAccount(current: MeshDaemonStatus, next: MeshDaemonStatus) -> Bool {
            if matchesBaselineAccount(current) {
                return true
            }
            if next.loggedIn {
                return MeshDaemonController.sameLoggedInAccount(current, next)
            }
            return !current.loggedIn
        }

        func matchesAuthoritativeLogin(_ status: MeshDaemonStatus) -> Bool {
            guard status.loggedIn,
                  let actualUsername = status.user?.username.trimmingCharacters(in: .whitespacesAndNewlines),
                  actualUsername.caseInsensitiveCompare(username) == .orderedSame else {
                return false
            }
            let actualServer = status.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if !actualServer.isEmpty && !MeshDaemonController.isSameServerURL(actualServer, serverURL) {
                return false
            }
            let previousUsername = baselineStatus.user?.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let previousServer = baselineStatus.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let wasSameAccount = baselineStatus.loggedIn
                && previousUsername?.caseInsensitiveCompare(username) == .orderedSame
                && (previousServer.isEmpty
                    || MeshDaemonController.isSameServerURL(previousServer, serverURL))
            return !wasSameAccount
        }
    }

    private nonisolated static func sameLoggedInAccount(_ lhs: MeshDaemonStatus, _ rhs: MeshDaemonStatus) -> Bool {
        guard lhs.loggedIn, rhs.loggedIn else { return false }
        guard lhs.sshAccountScope == rhs.sshAccountScope else { return false }
        let lhsUser = lhs.user?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rhsUser = rhs.user?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard lhsUser.caseInsensitiveCompare(rhsUser) == .orderedSame else { return false }
        let lhsServer = normalizeServerURL(lhs.serverUrl)
        let rhsServer = normalizeServerURL(rhs.serverUrl)
        if !lhsServer.isEmpty && !rhsServer.isEmpty {
            return lhsServer == rhsServer
        }
        return true
    }

    nonisolated static func isSameServerURL(_ lhs: String, _ rhs: String) -> Bool {
        normalizeServerURL(lhs) == normalizeServerURL(rhs)
    }

    private nonisolated static func normalizeServerURL(_ raw: String) -> String {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }
}
