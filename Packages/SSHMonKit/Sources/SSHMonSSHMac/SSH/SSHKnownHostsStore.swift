#if os(macOS)
import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared

/// Manages the app-scoped known_hosts store so jump/target HostKeyAlias hashes
/// do not pollute ~/.ssh/known_hosts, and supports explicit trust reset after OS reinstalls.
public enum SSHKnownHostsStore {
    public static var defaultKnownHostsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(BrandConstants.appSupportDirName, isDirectory: true).appendingPathComponent("known_hosts")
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
        if let hostSSHToken = configuration.hostSSHKnownHostToken {
            targets.append(hostSSHToken)
            targets.append("[\(hostSSHToken)]:22")
            if let scopeKey = configuration.hostSSHTrustScopeKey {
                targets.append(scopeKey)
            }
        } else {
            let host = configuration.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty {
                targets.append(host)
                let port = configuration.port ?? 22
                targets.append("[\(host)]:\(port)")
            }
        }

        try removeEntries(targets: targets, in: appFile)

        if includeUserKnownHosts {
            let userKnownHosts = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".ssh/known_hosts")
            if FileManager.default.fileExists(atPath: userKnownHosts.path) {
                // Only remove the exact requested host/alias entries.
                try removeEntries(targets: targets, in: userKnownHosts)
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
            try keygen.run()
            keygen.waitUntilExit()
            guard keygen.terminationStatus == 0 else {
                throw SSHError.localPreparationFailed("无法更新 known_hosts 文件。")
            }
        }
        // ssh-keygen -R leaves a .old backup file next to the target; remove only our appFile backup.
        if fileURL.lastPathComponent == "known_hosts" && fileURL.path.contains("/\(BrandConstants.appSupportDirName)/") {
            let backup = URL(fileURLWithPath: fileURL.path + ".old")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    /// Sandbox-safe pure-Swift host key reset (supports both plain and OpenSSH `|1|salt|hmac` hashed lines).
    public static func resetHostTrustPureSwift(
        for configuration: SSHConnectionConfiguration,
        appFile: URL = defaultKnownHostsURL
    ) throws {
        var targets: [String] = []
        if let alias = SSHArguments.hostKeyAlias(configuration) {
            targets.append(alias)
        }
        if let hostSSHToken = configuration.hostSSHKnownHostToken {
            targets.append(hostSSHToken)
            targets.append("[\(hostSSHToken)]:22")
            if let scopeKey = configuration.hostSSHTrustScopeKey {
                targets.append(scopeKey)
            }
        } else {
            let host = configuration.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty {
                let port = configuration.port ?? 22
                if port == 22 {
                    targets.append(host)
                }
                targets.append("[\(host)]:\(port)")
            }
        }
        try removeEntriesPureSwift(targets: targets, in: appFile)
    }

    public static func removeEntriesPureSwift(targets: [String], in fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true else { return }

        let targetSet = Set(targets.map { $0.lowercased() }.filter { !$0.isEmpty && !$0.hasPrefix("-") })
        guard !targetSet.isEmpty else { return }

        let rawContent = try String(contentsOf: fileURL, encoding: .utf8)
        var keptLines: [String] = []
        var modified = false

        for line in rawContent.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let str = String(line)
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            // A user pin reset does not modify host CA or revocation policy.
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("@") {
                keptLines.append(str)
                continue
            }
            let fields = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 3 else {
                keptLines.append(str)
                continue
            }
            let hostField = String(fields[0])
            let remainingHosts = hostField.split(separator: ",").map(String.init).filter { token in
                !knownHostTokenMatches(token, targets: targetSet)
            }
            if remainingHosts.isEmpty {
                modified = true
                continue
            }
            if remainingHosts.count != hostField.split(separator: ",").count {
                modified = true
                let rebuilt = ([remainingHosts.joined(separator: ",")] + fields.dropFirst().map(String.init)).joined(separator: " ")
                keptLines.append(rebuilt)
            } else {
                keptLines.append(str)
            }
        }

        guard modified else { return }
        while keptLines.last == "" { keptLines.removeLast() }
        let output = keptLines.isEmpty ? "" : keptLines.joined(separator: "\n") + "\n"
        let tempURL = fileURL.deletingLastPathComponent().appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        try Data(output.utf8).write(to: tempURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tempURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static func knownHostTokenMatches(_ token: String, targets: Set<String>) -> Bool {
        if targets.contains(token.lowercased()) {
            return true
        }
        // OpenSSH hashed hostname format: |1|<base64-salt>|<base64-hmac-sha1>
        if token.hasPrefix("|1|") {
            let parts = token.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let salt = Data(base64Encoded: String(parts[2])),
                  let expectedHash = Data(base64Encoded: String(parts[3])) else {
                return false
            }
            let key = SymmetricKey(data: salt)
            for target in targets {
                let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(target.utf8), using: key)
                if Data(mac) == expectedHash {
                    return true
                }
            }
        }
        return false
    }
}
#endif
