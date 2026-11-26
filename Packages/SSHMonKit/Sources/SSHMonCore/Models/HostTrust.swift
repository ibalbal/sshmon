import Foundation

public enum HostTrust {
    public static func request(prompt: String, hint: String?) -> SSHAuthenticationRequest {
        let isHostPrompt = prompt.hasPrefix("The authenticity of host '") &&
            prompt.contains("Are you sure you want to continue connecting")
        if hint == "confirm" || isHostPrompt {
            let fingerprint = prompt.range(of: "SHA256:[A-Za-z0-9+/=]+", options: .regularExpression)
                .map { String(prompt[$0]) }
            return SSHAuthenticationRequest(kind: .hostTrust, prompt: prompt, fingerprint: fingerprint)
        }
        if SSHPasswordPrompt.target(from: prompt) != nil {
            return SSHAuthenticationRequest(kind: .password, prompt: prompt)
        }
        if prompt.hasPrefix("Enter passphrase for key '") && prompt.hasSuffix(": ") {
            return SSHAuthenticationRequest(kind: .privateKeyPassphrase, prompt: prompt)
        }
        return SSHAuthenticationRequest(kind: .challenge, prompt: prompt)
    }

    public static func failure(for standardError: String) -> SSHError {
        if standardError.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") ||
            standardError.contains("REVOKED HOST KEY DETECTED") { return .hostKeyChanged }
        if standardError.contains("Host key verification failed") { return .hostTrustFailed }
        if standardError.contains("Permission denied") || standardError.contains("Authentication failed") {
            return .authenticationFailed
        }
        return .connectionFailed
    }
}

/// Recognize only a target-bound password request. OTP, verification codes and
/// arbitrary keyboard-interactive challenges still require explicit input.
package enum SSHPasswordPrompt {
    package static func target(from prompt: String) -> (username: String, host: String)? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let target: String
        if text.range(of: "^[^@\\s()]+@[^\\s()']+'s password:$", options: .regularExpression) != nil {
            target = String(text.dropLast("'s password:".count))
        } else if text.range(of: "^\\([^@\\s()]+@[^\\s()]+\\) [Pp]assword:$", options: .regularExpression) != nil {
            target = String(text.dropFirst().dropLast(") Password:".count))
        } else { return nil }
        guard let separator = target.firstIndex(of: "@") else { return nil }
        return (String(target[..<separator]), String(target[target.index(after: separator)...]))
    }
}
