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
        if value.usesPeerHostSSH {
            // HOST_SSH: the peer only ever dials its own loopback sshd; no client-chosen target.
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

    static func make(_ value: SSHConnectionConfiguration) -> [String] {
        var arguments = ["-T", "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
                         "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=\(value.connectionTimeoutSeconds)",
                         "-o", "IPQoS=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
                         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
                         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
                         "-o", "PermitLocalCommand=no", "-o", "ForkAfterAuthentication=no", "-o", "LogLevel=ERROR"]
        let appKnownHosts = value.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        arguments += ["-o", "UserKnownHostsFile=" + SSHKnownHostsStore.optionValue(appFile: appKnownHosts, includeUserDefault: value.knownHostsPath == nil)]
        if !value.usesSSHConfig || value.jumpChannelID != nil || value.peerNodeID != nil { arguments += ["-F", "/dev/null"] }
        if value.jumpChannelID != nil {
            // No authenticated jump master means no network fallback.
            arguments += ["-o", "ProxyCommand=" + (value.jumpProxyCommand ?? "/usr/bin/false"), "-o", "ProxyJump=none"]
        } else if value.peerNodeID != nil {
            // Missing netd or control socket must fail closed, never fall back to local LAN.
            arguments += ["-o", "ProxyCommand=" + meshProxyCommand(value), "-o", "ProxyJump=none"]
        } else if let directProxy = directDialProxyCommand(value) {
            // Bypass local TUN proxy on the outer SSH TCP socket only; never affects remote shell network.
            arguments += ["-o", "ProxyCommand=" + directProxy, "-o", "ProxyJump=none"]
        }
        if let alias = hostKeyAlias(value) {
            arguments += ["-o", "HostKeyAlias=" + alias]
        }
        if !value.allowsAuthenticationInteraction {
            // Let only our query-scoped silent Keychain reader provide secrets
            // through askpass. Do not let Apple's ssh independently open UI.
            arguments += ["-o", "UseKeychain=no", "-o", "AddKeysToAgent=no"]
        }
        if let username = value.username { arguments += ["-l", username] }
        if let port = value.port { arguments += ["-p", String(port)] }
        switch value.authentication {
        case .automatic: break
        case .password:
            arguments += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"]
        case .privateKey:
            arguments += ["-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes"]
        }
        if let path = value.identityFile, !path.isEmpty, !path.hasPrefix("keychain://") {
            arguments += ["-i", NSString(string: path).expandingTildeInPath]
        }
        // Only the fixed command crosses the remote shell boundary. Script bytes
        // travel over stdin, never via string interpolation of host/user input.
        arguments += ["-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
        return arguments
    }

    static func monitorMaster(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let options = Array(make(value).dropLast(4)).map {
            switch $0 {
            case "ControlMaster=no": return "ControlMaster=yes"
            case "ControlPath=none": return "ControlPath=" + controlPath
            default: return $0
            }
        }
        // Adding -M after ControlMaster=yes switches OpenSSH to "ask" mode.
        // That prompts for every mux channel and can reject collector sessions.
        return options + ["-N", value.host]
    }

    /// Interactive terminal and jump masters tolerate brief Wi-Fi/VPN/NAT jitter (300s)
    /// while keeping TCP keepalives active so NAT tables never silently drop idle sessions.
    static func interactiveMaster(_ value: SSHConnectionConfiguration, controlPath: String) -> [String] {
        let options = Array(make(value).dropLast(4)).map {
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
        // A missing master must fail closed instead of authenticating again.
        // ProxyCommand must precede ProxyJump, including "none": OpenSSH keeps
        // the first of those directives and otherwise ignores our false proxy.
        return options + ["-o", "ProxyCommand=/usr/bin/false", "-o", "ProxyJump=none",
                          "-o", "RemoteCommand=none", value.host, "LC_ALL=C sh -s"]
    }

    static func interactiveSession(
        _ value: SSHConnectionConfiguration,
        controlPath: String,
        remoteUTF8Locale: String? = nil,
        bootstrapLoginShell: Bool = false
    ) -> [String] {
        // Reuse the existing fail-closed mux options; never silently fall back to
        // a different connection or send a collector command into a user's shell.
        // Block client LC_* and only forward LANG (or bootstrap `$SHELL -l` if remote
        // sshd ignores AcceptEnv) when verified installed on the remote host.
        let base = Array(monitorSession(value, controlPath: controlPath).dropLast(4)).map { $0 == "-T" ? "-tt" : $0 }
        if let locale = remoteUTF8Locale, SSHInteractiveConnection.isValidLocaleIdentifier(locale) {
            if bootstrapLoginShell {
                let bootstrap = "sh -c 'LANG=\(locale); export LANG; unset LC_ALL; exec \"${SHELL:-/bin/sh}\" -l'"
                return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", "-o", "RemoteCommand=none", value.host, bootstrap]
            }
            return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", value.host]
        }
        return base + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=-LANG", value.host]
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
        // ProxyCommand is interpreted by OpenSSH, then a shell. Escape both.
        return words.map { "'" + $0.replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }
}
#endif
