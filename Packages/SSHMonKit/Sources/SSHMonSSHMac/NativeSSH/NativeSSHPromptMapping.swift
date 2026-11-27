#if os(macOS)
import Foundation
import SSHMonCore

enum NativeSSHPromptMapper {
    static func convert(
        _ item: NativeSSHPromptItem,
        configuration: SSHConnectionConfiguration
    ) -> (SSHAuthenticationRequest, SSHConnectionConfiguration) {
        let isJump = isJumpPrompt(item, configuration: configuration)
        let targetConfig: SSHConnectionConfiguration
        if isJump, let jump = configuration.jumpHost {
            targetConfig = jump.configuration(
                useSavedCredentials: configuration.jumpUsesSavedCredentials ?? configuration.useSavedCredentials,
                allowsInteraction: configuration.allowsAuthenticationInteraction,
                timeout: configuration.connectionTimeoutSeconds
            )
        } else {
            targetConfig = configuration
        }

        let effectiveHost = item.host.isEmpty ? targetConfig.host : item.host
        let effectiveUser = item.username.isEmpty ? (targetConfig.username ?? "") : item.username
        let targetLabel = (isJump ? "跳板 · " : "") + (effectiveUser.isEmpty ? effectiveHost : "\(effectiveUser)@\(effectiveHost)")
        let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInstruction = item.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPromptText = item.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fingerprint = item.fingerprint.isEmpty ? nil : item.fingerprint
        let algorithm = item.algorithm.isEmpty ? nil : item.algorithm

        switch item.kind {
        case "hostKeyUnknown":
            let prompt = cleanPromptText.isEmpty
                ? "首次连接服务器 \(effectiveHost):\(item.port)，请核对 \(algorithm ?? "SSH") 主机密钥指纹。"
                : SSHOutputSanitizer.clean(cleanPromptText)
            return (
                SSHAuthenticationRequest(
                    kind: .hostTrust, prompt: prompt, fingerprint: fingerprint,
                    target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? "确认首次连接的服务器" : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: false, hostKeyAlgorithm: algorithm, isHostKeyChanged: false
                ),
                targetConfig
            )
        case "hostKeyChanged":
            let prompt = cleanPromptText.isEmpty
                ? "警告：服务器 \(effectiveHost):\(item.port) 的主机密钥已发生变化！请核对新的 \(algorithm ?? "SSH") 指纹后再决定是否信任。"
                : SSHOutputSanitizer.clean(cleanPromptText)
            return (
                SSHAuthenticationRequest(
                    kind: .hostTrust, prompt: prompt, fingerprint: fingerprint,
                    target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? "服务器主机密钥已变更" : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: false, hostKeyAlgorithm: algorithm, isHostKeyChanged: true
                ),
                targetConfig
            )
        case "password":
            let compatPrompt: String
            if SSHPasswordPrompt.target(from: cleanPromptText) != nil {
                compatPrompt = cleanPromptText
            } else if !effectiveUser.isEmpty && !effectiveHost.isEmpty {
                compatPrompt = "\(effectiveUser)@\(effectiveHost)'s password: "
            } else {
                compatPrompt = cleanPromptText.isEmpty ? "请输入 SSH 登录密码：" : SSHOutputSanitizer.clean(cleanPromptText)
            }
            return (
                SSHAuthenticationRequest(
                    kind: .password, prompt: compatPrompt, target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? nil : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: item.echo
                ),
                targetConfig
            )
        case "passphrase":
            let prompt = cleanPromptText.isEmpty ? "请输入 SSH 私钥口令：" : SSHOutputSanitizer.clean(cleanPromptText)
            return (
                SSHAuthenticationRequest(
                    kind: .privateKeyPassphrase, prompt: prompt, target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? nil : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: item.echo
                ),
                targetConfig
            )
        case "oneTimeCode":
            let parts = [cleanInstruction, cleanPromptText].filter { !$0.isEmpty }
            let prompt = parts.isEmpty ? "请输入二次验证（2FA / OTP）动态验证码：" : SSHOutputSanitizer.clean(parts.joined(separator: "\n"))
            return (
                SSHAuthenticationRequest(
                    kind: .oneTimeCode, prompt: prompt, target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? "二次身份验证 (2FA)" : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: item.echo
                ),
                targetConfig
            )
        default:
            let parts = [cleanInstruction, cleanPromptText].filter { !$0.isEmpty }
            let prompt = parts.isEmpty ? "请完成 SSH 认证挑战：" : SSHOutputSanitizer.clean(parts.joined(separator: "\n"))
            return (
                SSHAuthenticationRequest(
                    kind: .challenge, prompt: prompt, target: targetLabel, isJumpHost: isJump,
                    promptTitle: cleanTitle.isEmpty ? nil : cleanTitle,
                    instruction: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    promptText: cleanPromptText.isEmpty ? nil : cleanPromptText,
                    echo: item.echo
                ),
                targetConfig
            )
        }
    }

    private static func isJumpPrompt(_ item: NativeSSHPromptItem, configuration: SSHConnectionConfiguration) -> Bool {
        guard let jump = configuration.jumpHost else { return false }
        let matchesJumpHost = !item.host.isEmpty && item.host.caseInsensitiveCompare(jump.host) == .orderedSame
        let matchesTargetHost = !item.host.isEmpty && item.host.caseInsensitiveCompare(configuration.host) == .orderedSame
        if matchesJumpHost && !matchesTargetHost { return true }
        if matchesJumpHost && matchesTargetHost {
            return item.port == jump.port && item.port != (configuration.port ?? 22)
        }
        return false
    }
}

enum NativeSSHErrorClassifier {
    static func classify(stderr: String, bridgeReason: SSHError? = nil) -> SSHError {
        if let bridgeReason { return bridgeReason }
        let lower = stderr.lowercased()
        if lower.contains("host key changed")
            || lower.contains("hostkeychanged")
            || lower.contains("remote host identification has changed")
            || lower.contains("host key mismatch") {
            return .hostKeyChanged
        }
        if lower.contains("host key verification failed")
            || lower.contains("unknown host key")
            || lower.contains("host key rejected")
            || lower.contains("untrusted host") {
            return .hostTrustFailed
        }
        if lower.contains("unable to authenticate")
            || lower.contains("authentication failed")
            || lower.contains("permission denied")
            || lower.contains("no supported methods remain")
            || lower.contains("passphrase")
            || lower.contains("auth rejected") {
            return .authenticationFailed
        }
        if lower.contains("timed out") || lower.contains("i/o timeout") || lower.contains("deadline exceeded") {
            return .timedOut
        }
        return HostTrust.failure(for: stderr)
    }
}
#endif
