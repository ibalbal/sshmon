#if os(macOS)
import Foundation
import SSHMonCore

/// Host trust and stored credentials still use the macOS control plane.
public actor AirTTYHostCredentialMaintenance {
    public static let shared = AirTTYHostCredentialMaintenance()

    private init() {}

    public func resetHostTrust(configuration: SSHConnectionConfiguration, includeUserKnownHosts: Bool = true) throws {
        let appKnownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        if let backend = SSHInProcessCoreRegistry.shared.effectiveSSHBackend {
            let client = InProcessSSHClient(backend: backend)
            if let hostSSHToken = configuration.hostSSHKnownHostToken {
                try client.resetKnownHostSync(
                    host: hostSSHToken,
                    port: 22,
                    knownHostsPath: appKnownHosts.path
                )
            } else {
                try client.resetKnownHostSync(
                    host: configuration.host,
                    port: configuration.port ?? 22,
                    knownHostsPath: appKnownHosts.path
                )
            }
            try SSHKnownHostsStore.resetHostTrustPureSwift(for: configuration, appFile: appKnownHosts)
            return
        }
        try SSHKnownHostsStore.resetHostTrust(for: configuration, appFile: appKnownHosts, includeUserKnownHosts: includeUserKnownHosts)
    }

    public func forgetSavedCredentials(
        configuration: SSHConnectionConfiguration,
        credentialStore: any CredentialsStoring = CredentialsStore()
    ) throws {
        // Stable server scope survives edits to username, port, key, or SSH-config mode.
        try credentialStore.delete(prefix: SSHCredentialReference.serverPrefix(configuration))
        // The pre-release v1 hash had no recoverable server index. Remove the
        // current legacy context too; unrelated legacy contexts are not guessed.
        try credentialStore.delete(prefix: SSHCredentialReference.legacyPrefix(configuration))
    }
}
#endif
