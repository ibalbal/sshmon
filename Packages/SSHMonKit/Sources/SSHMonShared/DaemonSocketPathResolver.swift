import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Resolves the macOS Direct `airtty-netd` Unix domain control socket path while
/// enforcing macOS `sockaddr_un.sun_path`'s hard 104-byte limit (103 UTF-8 bytes + NUL).
///
/// Resolution order (Master Plan Section 5.2):
/// 1. `<home>/Library/Application Support/AirTTY/run/c.sock` (when UTF-8 bytes `< 100`)
/// 2. `<home>/Library/Caches/AirTTY/c.sock` (when UTF-8 bytes `< 100`)
/// 3. `/tmp/at-<uid>/c.sock`
public enum DaemonSocketPathResolver {
    /// Total byte capacity of `sockaddr_un.sun_path` on Darwin/macOS (including NUL terminator).
    public static let sunPathByteLimit = 104
    /// Maximum usable UTF-8 bytes before the trailing NUL terminator.
    public static let maxSunPathUTF8Bytes = sunPathByteLimit - 1
    /// Conservative UTF-8 byte ceiling; paths with `utf8.count >= 100` trigger fallback.
    public static let fallbackThresholdUTF8Bytes = 100

    public enum Tier: String, Equatable, Sendable {
        case applicationSupport
        case caches
        case temporary
    }

    public struct Resolution: Equatable, Sendable {
        public let path: String
        public let tier: Tier
        public let utf8ByteCount: Int

        public init(path: String, tier: Tier) {
            self.path = path
            self.tier = tier
            self.utf8ByteCount = path.utf8.count
        }
    }

    public static func currentUID() -> UInt32 {
        #if canImport(Darwin)
        return UInt32(Darwin.getuid())
        #else
        return 0
        #endif
    }

    public static func primaryPath(homeDirectory: String = NSHomeDirectory()) -> String? {
        joinPOSIX(
            homeDirectory: homeDirectory,
            suffix: "Library/Application Support/\(BrandConstants.appSupportDirName)/run/\(BrandConstants.controlSocketName)"
        )
    }

    public static func cachesPath(homeDirectory: String = NSHomeDirectory()) -> String? {
        joinPOSIX(
            homeDirectory: homeDirectory,
            suffix: "Library/Caches/\(BrandConstants.appSupportDirName)/\(BrandConstants.controlSocketName)"
        )
    }

    public static func temporaryPath(uid: UInt32 = currentUID()) -> String {
        "/tmp/at-\(uid)/\(BrandConstants.controlSocketName)"
    }

    public static func defaultStateDirectoryPath(homeDirectory: String = NSHomeDirectory()) -> String? {
        joinPOSIX(
            homeDirectory: homeDirectory,
            suffix: "Library/Application Support/\(BrandConstants.appSupportDirName)/mesh"
        )
    }

    public static func fitsSunPath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && path.utf8.count <= maxSunPathUTF8Bytes
    }

    public static func resolve(
        homeDirectory: String = NSHomeDirectory(),
        uid: UInt32 = currentUID()
    ) -> Resolution {
        if let primary = primaryPath(homeDirectory: homeDirectory),
           !primary.contains("\0"),
           primary.utf8.count < fallbackThresholdUTF8Bytes {
            return Resolution(path: primary, tier: .applicationSupport)
        }
        if let caches = cachesPath(homeDirectory: homeDirectory),
           !caches.contains("\0"),
           caches.utf8.count < fallbackThresholdUTF8Bytes {
            return Resolution(path: caches, tier: .caches)
        }
        return Resolution(path: temporaryPath(uid: uid), tier: .temporary)
    }

    public static func resolvePath(
        homeDirectory: String = NSHomeDirectory(),
        uid: UInt32 = currentUID()
    ) -> String {
        resolve(homeDirectory: homeDirectory, uid: uid).path
    }

    private static func joinPOSIX(homeDirectory: String, suffix: String) -> String? {
        guard !homeDirectory.isEmpty else { return nil }
        var trimmed = homeDirectory
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed == "/" {
            return "/\(suffix)"
        }
        return "\(trimmed)/\(suffix)"
    }
}
