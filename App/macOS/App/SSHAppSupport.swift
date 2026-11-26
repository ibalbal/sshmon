import Foundation
import SSHMonCore
import SSHMonSSHMac

enum SSHAppSupport {
    /// Resolves the netd helper to use for an A-side TUN bypass of a direct (non-Mesh) SSH host,
    /// or nil when the bypass is off for this host, the helper is unavailable, or the user's own
    /// ~/.ssh/config already defines a ProxyCommand/ProxyJump for it (never overridden).
    /// The `ssh -G` probe runs off the main actor.
    @MainActor static func directBypassNetdURL(for server: ServerDefinition,
                                    globalEnabled: Bool,
                                    netdProvider: () -> URL?) async -> URL? {
        guard server.peerNodeID == nil,
              server.tunBypassPolicy.resolvesToBypass(globalEnabled: globalEnabled),
              let candidate = netdProvider() ?? netdURL(),
              FileManager.default.isExecutableFile(atPath: candidate.path) else { return nil }
        // App jump hosts run with -F /dev/null, so only direct hosts consult the user's config.
        if server.usesSSHConfig && server.jumpChannelID == nil,
           await SSHUserConfigProxyProbe.definesProxyAsync(host: server.host, username: server.username) {
            return nil
        }
        return candidate
    }

    static func helperURL() -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/SSHMonAskpass")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let adjacent = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("SSHMonAskpass")
        return FileManager.default.isExecutableFile(atPath: adjacent.path) ? adjacent : nil
    }

    static func netdURL(candidates: [URL]? = nil) -> URL? {
        let fm = FileManager.default
        let searchList: [URL]
        if let candidates {
            searchList = candidates
        } else {
            var urls: [URL] = [
                Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sshmon-netd"),
                URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("sshmon-netd")
            ]
            let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            urls.append(cwd.appendingPathComponent("build/SSH Mon.app/Contents/Helpers/sshmon-netd"))
            urls.append(cwd.appendingPathComponent(".build/mesh/sshmon-netd"))

            var parent = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            for _ in 0..<6 {
                parent = parent.deletingLastPathComponent()
                if fm.fileExists(atPath: parent.appendingPathComponent("SSHMon.xcodeproj").path)
                    || fm.fileExists(atPath: parent.appendingPathComponent("Package.swift").path) {
                    urls.append(parent.appendingPathComponent("build/SSH Mon.app/Contents/Helpers/sshmon-netd"))
                    urls.append(parent.appendingPathComponent(".build/mesh/sshmon-netd"))
                    break
                }
            }
            searchList = urls
        }
        return searchList.first { fm.isExecutableFile(atPath: $0.path) }
    }
}
