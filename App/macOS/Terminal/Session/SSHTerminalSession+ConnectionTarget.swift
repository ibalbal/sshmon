import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    func connectionTarget() throws -> AirTTYTarget {
        let configuration = server.sshConfiguration(
            useSavedCredentials: useSavedCredentialsProvider(),
            jumpHost: storedJumpHost
        )
        let persistentSession = AirTTYPersistentSession(
            mode: persistentSessionMode,
            name: configuration.persistentSessionName ?? TerminalShellIntegration.sanitizedSessionName(
                instanceNumber: instanceNumber,
                paneSlot: splitPaneSlot
            )
        )
        return try configuration.connectionTarget(
            local: server.id == WorkbenchNodeItem.localMacNodeID,
            peerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil,
            persistentSession: persistentSession
        )
    }
}
