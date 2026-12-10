import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    func connectionTarget() throws -> AirTTYTarget {
        let serverID = server.id.uuidString
        if server.id == WorkbenchNodeItem.localMacNodeID {
            return AirTTYTarget(serverID: serverID, local: true)
        }
        if let peerNodeID = server.peerNodeID, server.isPeerSelfHost {
            // The daemon recognizes its own node ID and routes it to its local PTY host.
            return AirTTYTarget(serverID: serverID, peerNodeID: peerNodeID, peerService: .peer)
        }

        let allowsSavedCredentials = useSavedCredentialsProvider()
        let jumps = try connectionJumpChain()
        let configuration = server.sshConfiguration(useSavedCredentials: allowsSavedCredentials, jumpChain: jumps)
        let store = CredentialsStore()
        let credentials = AirTTYConnectionCredentials.resolve(configuration: configuration, credentialStore: store)
        let jumpChain = jumps.map { hop in
            let configuration = hop.configuration(useSavedCredentials: allowsSavedCredentials)
            let credentials = AirTTYConnectionCredentials.resolve(configuration: configuration, credentialStore: store)
            return AirTTYJumpConfig(
                id: hop.id.uuidString.lowercased(),
                host: configuration.host,
                port: hop.port,
                username: configuration.username ?? "",
                authMethod: AirTTYConnectionCredentials.wireAuthMethod(configuration.authentication),
                password: credentials.password,
                privateKeyPath: credentials.wirePrivateKeyPath,
                identityFiles: credentials.expandedIdentityFiles,
                privateKeyPEM: credentials.privateKeyPEM,
                passphrase: credentials.passphrase,
                certificatePath: credentials.certificatePath,
                certificatePEM: credentials.certificatePEM,
                identityAgent: credentials.identityAgent,
                externalKeys: credentials.externalKeys
            )
        }
        let sshConfigAlias = configuration.usesSSHConfig && server.peerNodeID == nil && jumps.isEmpty
            ? configuration.host : nil
        let peerService: AirTTYPeerService? = server.peerNodeID.map { _ in
            server.usesPeerHostSSH ? .hostSSH : .subnet
        }
        let bypassOverride: AirTTYBypassOverride = switch server.tunBypassPolicy {
        case .inherit: .inherit
        case .bypass: .on
        case .allowTUN: .off
        }
        let persistentMode = persistentSessionMode == .off ? nil : persistentSessionMode.rawValue
        let persistentName = persistentMode.map { _ in
            configuration.persistentSessionName ?? TerminalShellIntegration.sanitizedSessionName(
                instanceNumber: instanceNumber,
                paneSlot: splitPaneSlot
            )
        }

        return AirTTYTarget(
            serverID: serverID,
            host: sshConfigAlias == nil ? configuration.host : "",
            port: configuration.port ?? 0,
            username: configuration.username ?? "",
            authMethod: AirTTYConnectionCredentials.wireAuthMethod(configuration.authentication),
            password: credentials.password,
            privateKeyPath: credentials.wirePrivateKeyPath,
            identityFiles: credentials.expandedIdentityFiles,
            privateKeyPEM: credentials.privateKeyPEM,
            passphrase: credentials.passphrase,
            certificatePath: credentials.certificatePath,
            certificatePEM: credentials.certificatePEM,
            identityAgent: credentials.identityAgent,
            externalKeys: credentials.externalKeys,
            timeoutSeconds: configuration.connectionTimeoutSeconds,
            bypassOverride: bypassOverride,
            peerNodeID: server.peerNodeID,
            peerService: peerService,
            sshConfigAlias: sshConfigAlias,
            jumpChain: jumpChain.isEmpty ? nil : jumpChain,
            preferredLocale: configuration.preferredLocale,
            persistentSessionMode: persistentMode,
            persistentSessionName: persistentName
        )
    }

    private func connectionJumpChain() throws -> [SSHJumpChannel] {
        guard let jumpID = server.jumpChannelID ?? storedJumpHost?.id else { return [] }
        var channels = SSHJumpChannelRegistry.shared.allChannels()
        if let storedJumpHost {
            channels.removeAll { $0.id == storedJumpHost.id }
            channels.append(storedJumpHost)
        }
        return try SSHJumpChannel.resolveChain(leafID: jumpID, channels: channels)
    }
}
