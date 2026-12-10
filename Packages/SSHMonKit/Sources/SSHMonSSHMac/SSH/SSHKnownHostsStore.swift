#if os(macOS)
import Foundation
import SSHMonShared

/// Prepares the application file used by the legacy SSH clients.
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
}
#endif
