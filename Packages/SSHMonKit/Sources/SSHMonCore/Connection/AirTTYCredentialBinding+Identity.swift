import Foundation

extension AirTTYCredentialBindingRegistry {
    struct ServerIdentity: Equatable {
        /// Derived through `SSHConnectionConfiguration.wireEndpoint`, the projection `connectionTarget` uses.
        let endpoint: AirTTYWireEndpoint
        let method: String
        let paths: AirTTYConfiguredIdentityPaths
        let engine: AirTTYEnginePreference
        let jumpChannelID: UUID?
        let authentication: AuthenticationMethod
        let privateKeyPath: String
        let identityFiles: [String]
        let certificatePath: String?
        let identityAgent: String?
        let identityID: UUID?
        let privateKeyBookmark: String?
        let certificateBookmark: String?
        let usesSSHConfig: Bool
        var credentialRevision: String?
    }

    struct JumpIdentity: Equatable {
        let host: String
        let port: Int
        /// The hop's wire username (`SSHJumpChannel.configuration`: trimmed, identity-profile fallback).
        let username: String
        let parentJumpChannelID: UUID?
        let method: String
        let paths: AirTTYConfiguredIdentityPaths
        let authentication: SSHAuthenticationMethod
        let identityFile: String
        let identityFiles: [String]
        let certificatePath: String?
        let identityAgent: String?
        let identityID: UUID?
        let privateKeyBookmark: String?
        let certificateBookmark: String?
        var credentialRevision: String?
    }

    public static func sameAuthority(_ lhs: ServerDefinition, _ rhs: ServerDefinition) -> Bool {
        lhs.id == rhs.id && serverIdentity(for: lhs) == serverIdentity(for: rhs)
    }

    public static func sameAuthority(_ lhs: SSHJumpChannel, _ rhs: SSHJumpChannel) -> Bool {
        lhs.id == rhs.id && jumpIdentity(for: lhs) == jumpIdentity(for: rhs)
    }

    static func serverIdentity(for server: ServerDefinition) -> ServerIdentity {
        // The same configuration and projection the platforms use to build the target (a direct peer record is
        // opened with its node ID as the direct peer). An empty chain avoids the global jump registry: with a
        // jump channel set the endpoint does not depend on the resolved hops beyond "has hops".
        let configuration = server.sshConfiguration(useSavedCredentials: false, allowsAuthenticationInteraction: false, jumpChain: [])
        let endpoint = configuration.wireEndpoint(peerNodeID: server.isPeerSelfHost ? server.peerNodeID : nil, hasHops: server.jumpChannelID != nil)
        return ServerIdentity(
            endpoint: endpoint,
            method: AirTTYTargetIdentityMetadata.wireAuthMethod(configuration.authentication),
            paths: .init(configuration),
            engine: server.enginePreference,
            jumpChannelID: server.jumpChannelID,
            authentication: server.authentication,
            privateKeyPath: server.privateKeyPath,
            identityFiles: server.identityFiles,
            certificatePath: server.certificatePath,
            identityAgent: server.identityAgent,
            identityID: server.identityID,
            privateKeyBookmark: server.privateKeyBookmarkBase64,
            certificateBookmark: server.certificateBookmarkBase64,
            usesSSHConfig: server.usesSSHConfig,
            credentialRevision: server.credentialRevision
        )
    }

    static func jumpIdentity(for jump: SSHJumpChannel) -> JumpIdentity {
        let configuration = jump.configuration(useSavedCredentials: false, allowsInteraction: false)
        return JumpIdentity(
            host: jump.host,
            port: jump.port,
            username: configuration.username ?? "",
            parentJumpChannelID: jump.parentJumpChannelID,
            method: AirTTYTargetIdentityMetadata.wireAuthMethod(configuration.authentication),
            paths: .init(configuration),
            authentication: jump.authentication,
            identityFile: jump.identityFile,
            identityFiles: jump.identityFiles,
            certificatePath: jump.certificatePath,
            identityAgent: jump.identityAgent,
            identityID: jump.identityID,
            privateKeyBookmark: jump.privateKeyBookmarkBase64,
            certificateBookmark: jump.certificateBookmarkBase64,
            credentialRevision: jump.credentialRevision
        )
    }
}
