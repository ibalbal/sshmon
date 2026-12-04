#if os(macOS)
import Foundation
import SSHMonCore

/// Multi-hop authenticated jump master chain for `systemOpenSSH` fallback transports,
/// supporting arbitrary `JumpChain` depth AND `Mesh + Jump` outer transport composition.
final class SSHJumpTransport: @unchecked Sendable {
    private let connections: [SSHInteractiveConnection]
    private(set) var credentialWarning = false

    private init(connections: [SSHInteractiveConnection]) {
        self.connections = connections
    }

    static func make(
        configuration: SSHConnectionConfiguration,
        helperURL: URL,
        credentialStore: any CredentialsStoring,
        interaction: @escaping SSHInteraction
    ) throws -> SSHJumpTransport? {
        let hops = configuration.effectiveJumpChain
        guard !hops.isEmpty else { return nil }
        let useSaved = configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials

        var built: [SSHInteractiveConnection] = []
        built.reserveCapacity(hops.count)

        do {
            for (index, hop) in hops.enumerated() {
                var endpoint = hop.configuration(
                    useSavedCredentials: useSaved,
                    allowsInteraction: configuration.allowsAuthenticationInteraction,
                    timeout: configuration.connectionTimeoutSeconds
                )
                if index == 0 {
                    // Outermost hop inherits Mesh / BypassTUN outer transport!
                    endpoint.peerNodeID = configuration.peerNodeID
                    endpoint.peerRouteMode = configuration.peerRouteMode
                    endpoint.meshControlSocket = configuration.meshControlSocket
                    endpoint.netdURL = configuration.netdURL
                    endpoint.bypassTUN = configuration.bypassTUN && configuration.peerNodeID == nil
                    if configuration.usesPeerHostSSH {
                        endpoint.host = ServerDefinition.hostSSHPlaceholderHost
                    }
                } else {
                    endpoint.bypassTUN = false
                    endpoint.netdURL = configuration.netdURL
                    // Mark that an upstream jump master will inject jumpProxyCommand during prepare().
                    endpoint.jumpProxyCommand = "/usr/bin/false"
                }
                let conn = try SSHInteractiveConnection(
                    configuration: endpoint,
                    helperURL: helperURL,
                    credentialStore: credentialStore,
                    needsLocaleNegotiation: false,
                    interaction: interaction
                )
                built.append(conn)
            }
            return SSHJumpTransport(connections: built)
        } catch {
            for c in built { c.cancel() }
            throw error
        }
    }

    func prepare(target: SSHConnectionConfiguration) throws -> String {
        do {
            var upstreamProxyCommand: String?
            for (idx, conn) in connections.enumerated() {
                if let upstreamProxyCommand {
                    conn.overrideJumpProxyCommand(upstreamProxyCommand)
                }
                let launch = try conn.authenticate()
                if launch.credentialWarning {
                    credentialWarning = true
                }
                let nextTarget: SSHConnectionConfiguration
                if idx + 1 < connections.count {
                    nextTarget = connections[idx + 1].configuration
                } else {
                    nextTarget = target
                }
                upstreamProxyCommand = conn.forwardingCommand(to: nextTarget)
            }
            return upstreamProxyCommand ?? "/usr/bin/false"
        } catch let error as SSHConnectionFailure {
            cancel()
            throw SSHConnectionFailure(reason: error.reason, stage: .jumpAuthentication, redactedDiagnostic: error.diagnostic)
        } catch let error as SSHError {
            cancel()
            if error == .cancelled { throw error }
            throw SSHConnectionFailure(reason: error, stage: .jumpAuthentication, redactedDiagnostic: "")
        }
    }

    func cancel() {
        for conn in connections.reversed() {
            conn.cancel()
        }
    }
}
#endif
