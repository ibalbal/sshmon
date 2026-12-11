import SSHMonCore

extension AirTTYAuthenticationPromptView {
    enum Content {
        case prompt(AirTTYPrompt)
        case revoked(host: String, username: String)

        var prompt: AirTTYPrompt? {
            guard case let .prompt(prompt) = self else { return nil }
            return prompt
        }

        var endpoint: String {
            let host: String
            let username: String
            switch self {
            case let .prompt(prompt):
                host = prompt.port == 22 ? prompt.host : "\(prompt.host):\(prompt.port)"
                username = prompt.username
            case let .revoked(revokedHost, revokedUser):
                host = revokedHost
                username = revokedUser
            }
            return username.isEmpty ? host : "\(username)@\(host)"
        }
        var hasCredentialFields: Bool {
            guard let prompt, prompt.requiresAnswer else { return false }
            switch prompt.kind {
            case .password, .passphrase, .oneTimeCode, .challenge: return true
            case .hostKeyUnknown, .hostKeyChanged, .externalSign: return false
            }
        }
    }
}
