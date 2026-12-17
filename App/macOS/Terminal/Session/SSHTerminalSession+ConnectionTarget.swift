import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    func connectionTarget() throws -> AirTTYConnectionTarget {
        try connectionParameters().target
    }

    func connectionParameters() throws -> (
        target: AirTTYConnectionTarget,
        credentialSource: any AirTTYCredentialSource
    ) {
        try originalBinding?.validate(in: AirTTYConnectionPresentation.shared.bindingRegistry)
        let configuration = server.sshConfiguration(
            useSavedCredentials: useSavedCredentialsProvider(),
            jumpHost: storedJumpHost
        )
        let isLocal = server.id == WorkbenchNodeItem.localMacNodeID
        let directPeerID = server.isPeerSelfHost ? server.peerNodeID : nil
        let persistentSession = AirTTYPersistentSession(
            mode: persistentSessionMode,
            name: configuration.persistentSessionName ?? TerminalShellIntegration.sanitizedSessionName(
                instanceNumber: instanceNumber,
                paneSlot: splitPaneSlot
            )
        )
        let target = try configuration.connectionTarget(
            local: isLocal,
            peerNodeID: directPeerID,
            persistentSession: persistentSession
        )
        let credentialSource = configuration.credentialSource(
            target: target,
            registry: AirTTYConnectionPresentation.shared.bindingRegistry,
            local: isLocal,
            peerNodeID: directPeerID
        )
        return (target, credentialSource)
    }
}
