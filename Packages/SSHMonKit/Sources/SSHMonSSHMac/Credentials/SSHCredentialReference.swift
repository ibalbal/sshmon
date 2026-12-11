#if os(macOS)
import CryptoKit
import Foundation
import SSHMonCore

enum SSHCredentialReference {
    static func prefix(_ configuration: SSHConnectionConfiguration) -> String {
        serverPrefix(configuration) + contextPrefix(configuration)
    }

    static func serverPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        let scope: String
        if let peerNodeID = configuration.peerNodeID {
            let tag = configuration.usesPeerHostSSH ? "\0host-ssh:" : "\0peer:"
            scope = configuration.identifier + tag + peerNodeID
        } else {
            scope = configuration.identifier
        }
        return "v2:" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    private static func contextPrefix(_ configuration: SSHConnectionConfiguration) -> String {
        var context = [configuration.identifier, configuration.host, configuration.username ?? "",
                     String(configuration.port ?? 22), configuration.authentication.rawValue,
                     configuration.identityFile ?? "", String(configuration.usesSSHConfig)]
        if let jump = configuration.jumpHost {
            context += [jump.id.uuidString, jump.host, String(jump.port), jump.username, jump.authentication.rawValue, jump.identityFile]
        }
        if let peerNodeID = configuration.peerNodeID {
            context += [(configuration.usesPeerHostSSH ? "host-ssh:" : "peer:") + peerNodeID]
        }
        let value = context.joined(separator: "\0")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() + ":"
    }

    static func make(_ configuration: SSHConnectionConfiguration, prompt: String) -> String {
        prefix(configuration) + SHA256.hash(data: Data(prompt.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public extension CredentialsStoring {
    func deleteSavedSSHCredentials(for configuration: SSHConnectionConfiguration) throws {
        try delete(prefix: SSHCredentialReference.serverPrefix(configuration))
        if let reference = configuration.credentialRef { try deletePassword(for: reference) }
    }
}
#endif
