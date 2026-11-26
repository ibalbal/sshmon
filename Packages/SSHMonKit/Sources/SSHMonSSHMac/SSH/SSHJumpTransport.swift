#if os(macOS)
import Foundation
import SSHMonCore

/// One independently authenticated jump master per monitor/terminal transport.
final class SSHJumpTransport: @unchecked Sendable {
    private let connection: SSHInteractiveConnection
    private(set) var credentialWarning = false
    private init(connection: SSHInteractiveConnection) { self.connection = connection }
    static func make(configuration: SSHConnectionConfiguration, helperURL: URL, credentialStore: any CredentialsStoring,
                     interaction: @escaping SSHInteraction) throws -> SSHJumpTransport? {
        guard let jump = configuration.jumpHost else { return nil }
        var endpoint = jump.configuration(useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials,
            allowsInteraction: configuration.allowsAuthenticationInteraction, timeout: configuration.connectionTimeoutSeconds)
        // First hop (A -> JumpHost) honors the outer TUN bypass setting; JumpHost -> B runs untouched on JumpHost.
        endpoint.bypassTUN = configuration.bypassTUN
        endpoint.netdURL = configuration.netdURL
        return SSHJumpTransport(connection: try SSHInteractiveConnection(configuration: endpoint, helperURL: helperURL,
            credentialStore: credentialStore, needsLocaleNegotiation: false, interaction: interaction))
    }
    func prepare(target: SSHConnectionConfiguration) throws -> String {
        do { credentialWarning = try connection.authenticate().credentialWarning; return connection.forwardingCommand(to: target) }
        catch let error as SSHConnectionFailure {
            throw SSHConnectionFailure(reason: error.reason, stage: .jumpAuthentication, redactedDiagnostic: error.diagnostic)
        } catch let error as SSHError {
            if error == .cancelled { throw error }
            throw SSHConnectionFailure(reason: error, stage: .jumpAuthentication, redactedDiagnostic: "")
        }
    }
    func cancel() { connection.cancel() }
}
#endif
