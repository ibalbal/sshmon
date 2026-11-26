#if os(macOS)
import Foundation
import SSHMonCore

/// Manages the app-scoped known_hosts store so jump/target HostKeyAlias hashes
/// do not pollute ~/.ssh/known_hosts, and supports explicit trust reset after OS reinstalls.
public enum SSHKnownHostsStore {
    public static var defaultKnownHostsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("SSHMon", isDirectory: true).appendingPathComponent("known_hosts")
    }

    public static func ensurePrepared(at url: URL = defaultKnownHostsURL) {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// OpenSSH checks every file in order and writes newly accepted keys to the first file.
    public static func optionValue(appFile: URL = defaultKnownHostsURL, includeUserDefault: Bool = true) -> String {
        let escaped = appFile.path.replacingOccurrences(of: "\"", with: "\\\"")
        return includeUserDefault ? "\"\(escaped)\" ~/.ssh/known_hosts" : "\"\(escaped)\""
    }

    /// Removes stored host keys for this endpoint after explicit user confirmation.
    /// The next connection will prompt to verify the new SHA256 fingerprint.
    public static func resetHostTrust(for configuration: SSHConnectionConfiguration,
                                      appFile: URL = defaultKnownHostsURL,
                                      includeUserKnownHosts: Bool = true) throws {
        var targets: [String] = []
        if let alias = SSHArguments.hostKeyAlias(configuration) {
            targets.append(alias)
        }
        let host = configuration.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            targets.append(host)
            let port = configuration.port ?? 22
            targets.append("[\(host)]:\(port)")
        }

        try removeEntries(targets: targets, in: appFile)

        if includeUserKnownHosts {
            let userKnownHosts = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".ssh/known_hosts")
            if FileManager.default.fileExists(atPath: userKnownHosts.path) {
                // Only remove the exact requested host/alias entries.
                try? removeEntries(targets: targets, in: userKnownHosts)
            }
        }
    }

    static func removeEntries(targets: [String], in fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true else { return }

        for target in Set(targets) where !target.isEmpty && !target.hasPrefix("-") {
            let keygen = Process()
            keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            keygen.arguments = ["-R", target, "-f", fileURL.path]
            keygen.standardInput = FileHandle.nullDevice
            keygen.standardOutput = FileHandle.nullDevice
            keygen.standardError = FileHandle.nullDevice
            keygen.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            try? keygen.run()
            keygen.waitUntilExit()
        }
        // ssh-keygen -R leaves a .old backup file next to the target; remove only our appFile backup.
        if fileURL.lastPathComponent == "known_hosts" && fileURL.path.contains("/SSHMon/") {
            let backup = URL(fileURLWithPath: fileURL.path + ".old")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
#endif
