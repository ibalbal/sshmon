#if os(macOS)
import CryptoKit
import Foundation
import SSHMonCore

package enum SSHArguments {
    package static func validate(_ value: SSHConnectionConfiguration) throws {
        try SSHConfigurationValidator.validate(value)
    }

    package static func hostKeyAlias(_ value: SSHConnectionConfiguration) -> String? {
        SSHConfigurationValidator.hostKeyAlias(value)
    }

    static func resolveIdentityAgentOptionValue(_ rawAgent: String?) -> String? {
        guard let trimmed = rawAgent?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        if trimmed.caseInsensitiveCompare("none") == .orderedSame {
            return "none"
        }
        if trimmed == "SSH_AUTH_SOCK" {
            return "SSH_AUTH_SOCK"
        }
        if trimmed.caseInsensitiveCompare("1password") == .orderedSame {
            return NSString(string: SSHConfigImporter.onePasswordAgentSocketPath).expandingTildeInPath
        }
        if trimmed.caseInsensitiveCompare("secretive") == .orderedSame {
            return NSString(string: SSHConfigImporter.secretiveAgentSocketPath).expandingTildeInPath
        }
        return NSString(string: trimmed).expandingTildeInPath
    }

    static func meshProxyCommand(_ value: SSHConnectionConfiguration) -> String {
        guard let peerNodeID = value.peerNodeID,
              MeshNodeIDValidator.isValid(peerNodeID),
              let netdPath = value.netdURL?.path, !netdPath.isEmpty,
              let controlSocket = value.meshControlSocket, !controlSocket.isEmpty,
              !netdPath.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }),
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return "/usr/bin/false"
        }
        func shellQuote(_ literal: String) -> String {
            "'" + literal.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        if value.usesPeerHostSSH && value.effectiveJumpChain.isEmpty {
            return "\(shellQuote(netdPath)) dial-host-ssh --control-socket \(shellQuote(controlSocket)) --peer \(shellQuote(peerNodeID))"
        }
        return "\(shellQuote(netdPath)) dial-tcp --control-socket \(shellQuote(controlSocket)) --peer \(shellQuote(peerNodeID)) --target '%h:%p'"
    }

    static func directDialProxyCommand(_ value: SSHConnectionConfiguration) -> String? {
        guard value.bypassTUN,
              let netdPath = value.netdURL?.path, !netdPath.isEmpty,
              !netdPath.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        func shellQuote(_ literal: String) -> String {
            "'" + literal.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let timeout = max(5, min(300, value.connectionTimeoutSeconds))
        return "\(shellQuote(netdPath)) direct-dial --target '%h:%p' --timeout \(timeout)"
    }

    static func make(_ value: SSHConnectionConfiguration, ephemeralAgentSocketPath: String? = nil) -> [String] {
        var arguments = ["-T", "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
                         "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=\(value.connectionTimeoutSeconds)",
                         "-o", "IPQoS=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
                         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
                         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
                         "-o", "PermitLocalCommand=no", "-o", "ForkAfterAuthentication=no", "-o", "LogLevel=ERROR"]
        let appKnownHosts = value.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        arguments += ["-o", "UserKnownHostsFile=" + SSHKnownHostsStore.optionValue(appFile: appKnownHosts, includeUserDefault: value.knownHostsPath == nil)]
        if !value.usesSSHConfig || value.jumpChannelID != nil || !value.effectiveJumpChain.isEmpty || value.peerNodeID != nil {
            arguments += ["-F", "/dev/null"]
        }
        if value.jumpChannelID != nil || !value.effectiveJumpChain.isEmpty || value.jumpProxyCommand != nil {
            arguments += ["-o", "ProxyCommand=" + (value.jumpProxyCommand ?? "/usr/bin/false"), "-o", "ProxyJump=none"]
        } else if value.peerNodeID != nil {
            arguments += ["-o", "ProxyCommand=" + meshProxyCommand(value), "-o", "ProxyJump=none"]
        } else if let directProxy = directDialProxyCommand(value) {
            arguments += ["-o", "ProxyCommand=" + directProxy, "-o", "ProxyJump=none"]
        }
        if let alias = hostKeyAlias(value) {
            arguments += ["-o", "HostKeyAlias=" + alias]
        }
        if !value.allowsAuthenticationInteraction {
            arguments += ["-o", "UseKeychain=no", "-o", "AddKeysToAgent=no"]
        }
        if let username = value.username { arguments += ["-l", username] }
        if let port = value.port { arguments += ["-p", String(port)] }

        let resolvedAgent = ephemeralAgentSocketPath
            ?? resolveIdentityAgentOptionValue(value.identityAgent ?? value.identityProfile?.identityAgent)

        switch value.authentication {
        case .automatic:
            if let resolvedAgent {
                arguments += ["-o", "IdentityAgent=" + resolvedAgent]
                if ephemeralAgentSocketPath != nil {
                    arguments += ["-o", "IdentityFile=/dev/null"]
                }
            }
        case .password:
            arguments += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"]
        case .privateKey:
            if let ephemeralSock = ephemeralAgentSocketPath {
                // Zero-disk-key authentication for keychain://, se://, and security-scoped bookmarks:
                // suppress ~/.ssh/id_* via IdentityFile=/dev/null while letting OpenSSH query our ephemeral AF_UNIX agent!
                arguments += [
                    "-o", "PreferredAuthentications=publickey,keyboard-interactive",
                    "-o", "IdentityAgent=" + ephemeralSock,
                    "-o", "IdentityFile=/dev/null"
                ]
            } else {
                arguments += ["-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes"]
                if let resolvedAgent {
                    arguments += ["-o", "IdentityAgent=" + resolvedAgent]
                }
            }
        }

        if ephemeralAgentSocketPath == nil {
            var keyFiles: [String] = []
            if let primary = value.identityFile, !primary.isEmpty {
                keyFiles.append(primary)
            }
            keyFiles.append(contentsOf: value.identityFiles)
            var seenExpanded: Set<String> = []
            for raw in keyFiles {
                let lower = raw.lowercased()
                guard !raw.isEmpty, !lower.hasPrefix("keychain://"), !lower.hasPrefix("se://") else { continue }
                let expanded = NSString(string: raw).expandingTildeInPath
                if seenExpanded.insert(expanded).inserted {
                    arguments += ["-i", expanded]
                }
            }
            if let certPath = (value.certificatePath ?? value.identityProfile?.certificatePath)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !certPath.isEmpty {
                arguments += ["-o", "CertificateFile=" + NSString(string: certPath).expandingTildeInPath]
            }
        }

        arguments += ["-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
        return arguments
    }

    static func monitorMaster(
        _ value: SSHConnectionConfiguration,
        controlPath: String,
        ephemeralAgentSocketPath: String? = nil
    ) -> [String] {
        let options = Array(make(value, ephemeralAgentSocketPath: ephemeralAgentSocketPath).dropLast(4)).map {
            switch $0 {
            case "ControlMaster=no": return "ControlMaster=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            default: return $0
            }
        }
        return options + ["-N", value.host]
    }

    static func interactiveMaster(
        _ value: SSHConnectionConfiguration,
        controlPath: String,
        ephemeralAgentSocketPath: String? = nil
    ) -> [String] {
        let options = Array(make(value, ephemeralAgentSocketPath: ephemeralAgentSocketPath).dropLast(4)).map {
            switch $0 {
            case "ControlMaster=no": return "ControlMaster=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            case "ServerAliveInterval=15": return "ServerAliveInterval=20"
            case "ServerAliveCountMax=2": return "ServerAliveCountMax=15"
            default: return $0
            }
        }
        return options + ["-o", "TCPKeepAlive=yes", "-N", value.host]
    }

    static func monitorSession(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        var muxOnly = value
        muxOnly.jumpProxyCommand = "/usr/bin/false"
        muxOnly.netdURL = nil
        muxOnly.meshControlSocket = nil
        muxOnly.bypassTUN = false
        let options = Array(make(muxOnly).dropLast(4)).map {
            switch $0 {
            case "BatchMode=no": return "BatchMode=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            case "StrictHostKeyChecking=ask": return "StrictHostKeyChecking=yes"
            default: return $0
            }
        }
        return options + ["-o", "ProxyCommand=/usr/bin/false", "-o", "ProxyJump=none",
                          "-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
    }

    static func interactiveSession(
        _ value: SSHConnectionConfiguration,
        controlPath: String,
        remoteUTF8Locale: String? = nil,
        bootstrapLoginShell: Bool = false
    ) -> [String] {
        let base = Array(monitorSession(value, controlPath: controlPath).dropLast(4)).map { $0 == "-T" ? "-tt" : $0 }
        let safeLocale = remoteUTF8Locale.flatMap { SSHInteractiveConnection.isValidLocaleIdentifier($0) ? $0 : nil }
        let persistentCmd = makePersistentShellBootstrap(
            mode: value.persistentSessionMode,
            rawName: value.persistentSessionName,
            locale: safeLocale,
            forceLocaleExport: bootstrapLoginShell
        )
        if let persistentCmd {
            let sendLang = safeLocale != nil ? "SendEnv=LANG" : "SendEnv=-LANG"
            return base + ["-o", "SendEnv=-LC_*", "-o", sendLang, "-o", "RemoteCommand=none", value.host, persistentCmd]
        }
        if safeLocale != nil {
            return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", value.host]
        }
        return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=-LANG", value.host]
    }

    private static func makePersistentShellBootstrap(
        mode: SSHPersistentSessionMode,
        rawName: String?,
        locale: String?,
        forceLocaleExport: Bool
    ) -> String? {
        if mode == .none {
            guard forceLocaleExport, let locale else { return nil }
            return "sh -c 'LANG=\(locale); export LANG; unset LC_ALL; exec \"${SHELL:-/bin/sh}\" -l'"
        }
        let safeSession = sanitizeSessionName(rawName)
        var prefix = ""
        if let locale {
            prefix = "LANG=\(locale); LC_CTYPE=\(locale); export LANG LC_CTYPE; unset LC_ALL; "
        }
        let fallback = "exec \"${SHELL:-/bin/sh}\" -l"
        let body: String
        switch mode {
        case .none:
            body = fallback
        case .tmux:
            body = "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \"\(safeSession)\"; else \(fallback); fi"
        case .zellij:
            body = "if command -v zellij >/dev/null 2>&1; then exec zellij attach -c \"\(safeSession)\"; else \(fallback); fi"
        case .auto:
            body = "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \"\(safeSession)\"; elif command -v zellij >/dev/null 2>&1; then exec zellij attach -c \"\(safeSession)\"; else \(fallback); fi"
        }
        return "sh -c '\(prefix)\(body)'"
    }

    private static func sanitizeSessionName(_ raw: String?) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let scalars = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter { allowed.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars.prefix(64)))
        return cleaned.isEmpty ? "sshmon" : cleaned
    }

    static func sftpSubsystem(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let base = Array(monitorSession(value, controlPath: controlPath).dropLast(2))
        return base + ["-s", value.host, "sftp"]
    }

    static func jumpForwardingCommand(jump: SSHConnectionConfiguration, controlPath: String, target: SSHConnectionConfiguration) -> String {
        let destination = "[\(target.host)]:\(target.port ?? 22)"
        let words = ["/usr/bin/ssh", "-F", "/dev/null", "-T", "-o", "BatchMode=yes",
                     "-o", "ProxyCommand=/usr/bin/false", "-o", "ProxyJump=none", "-o", "ControlMaster=no",
                     "-S", controlPath.replacingOccurrences(of: "%", with: "%%"), "-o", "ControlPersist=no", "-o", "ClearAllForwardings=yes",
                     "-o", "ForwardAgent=no", "-W", destination, "-p", String(jump.port ?? 22),
                     "-l", jump.username ?? "", jump.host]
        return words.map { "'" + $0.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }
}
#endif
