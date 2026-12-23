import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Whether this process hosts XCTest: an Xcode test host (which gets the
/// XCTest environment markers) or a SwiftPM runner (which only has XCTest loaded).
public enum AirTTYProcessKind {
    public static var isXCTestHost: Bool {
        isXCTestHost(environment: ProcessInfo.processInfo.environment, xcTestLoaded: NSClassFromString("XCTestCase") != nil)
    }

    public static func isXCTestHost(environment: [String: String], xcTestLoaded: Bool) -> Bool {
        xcTestLoaded || environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
    }
}

/// The only source of AirTTY's default on-disk locations: the data root
/// (`~/Library/Application Support/AirTTY`), netd's state directory and its
/// control socket. Every default path in the App and SSHMonKit comes from
/// `AirTTYDataPaths.current()`.
///
/// `AIRTTY_DATA_ROOT` is the one override: it moves the whole root, the
/// socket included. An XCTest host must set it (the test runner passes
/// `TEST_RUNNER_AIRTTY_DATA_ROOT`); without it the host stops, so a test can
/// never read or write the user's data.
///
/// Socket resolution without the override (`sockaddr_un.sun_path` holds 104
/// bytes, 103 UTF-8 bytes plus NUL):
/// 1. `<home>/Library/Application Support/AirTTY/run/c.sock` (when UTF-8 bytes `< 100`)
/// 2. `<home>/Library/Caches/AirTTY/c.sock` (when UTF-8 bytes `< 100`)
/// 3. `/tmp/at-<uid>/c.sock`
public enum AirTTYDataPaths {
    public static let rootOverrideKey = "AIRTTY_DATA_ROOT"
    /// Total byte capacity of `sockaddr_un.sun_path` on Darwin/macOS (including NUL terminator).
    public static let sunPathByteLimit = 104
    /// Maximum usable UTF-8 bytes before the trailing NUL terminator.
    public static let maxSunPathUTF8Bytes = sunPathByteLimit - 1
    /// Conservative UTF-8 byte ceiling; paths with `utf8.count >= 100` trigger fallback.
    public static let fallbackThresholdUTF8Bytes = 100

    public enum ResolutionError: Error, Equatable, CustomStringConvertible {
        case testHostWithoutOverride
        case unsafeTestRoot
        case relativeOverride(String)
        case overrideSocketTooLong(String)
        case noHomeDirectory

        public var description: String {
            switch self {
            case .unsafeTestRoot:
                "XCTest data root must be a dedicated temporary subdirectory"
            case .testHostWithoutOverride:
                "XCTest host without \(AirTTYDataPaths.rootOverrideKey): set TEST_RUNNER_\(AirTTYDataPaths.rootOverrideKey) to a per-run temporary directory"
            case .relativeOverride(let value):
                "\(AirTTYDataPaths.rootOverrideKey) must be an absolute path: \(value)"
            case .overrideSocketTooLong(let path):
                "control socket under \(AirTTYDataPaths.rootOverrideKey) exceeds sockaddr_un: \(path)"
            case .noHomeDirectory:
                "no home directory for the AirTTY data root"
            }
        }
    }

    public enum SocketTier: String, Equatable, Sendable {
        case override
        case applicationSupport
        case caches
        case temporary
    }

    public struct Root: Equatable, Sendable {
        public let directory: URL
        public let controlSocketPath: String
        public let socketTier: SocketTier

        /// netd's state directory.
        public var stateDirectory: URL { directory.appendingPathComponent("mesh", isDirectory: true) }
        /// Whether `AIRTTY_DATA_ROOT` moved the root away from the user's default.
        public var isOverridden: Bool { socketTier == .override }
        /// The MAS in-process engine's state directory.
        public var inProcessStateDirectory: URL { directory.appendingPathComponent("mesh-inproc", isDirectory: true) }

        public func file(_ name: String) -> URL {
            directory.appendingPathComponent(name, isDirectory: false)
        }
    }

    /// The process's data root. Stops the process when it cannot be resolved,
    /// for an XCTest host without the override in particular.
    public static func current() -> Root {
        do {
            return try resolve(
                environment: ProcessInfo.processInfo.environment,
                isXCTestHost: AirTTYProcessKind.isXCTestHost,
                homeDirectory: NSHomeDirectory(),
                uid: currentUID()
            )
        } catch {
            preconditionFailure("AirTTYDataPaths: \(error)")
        }
    }

    public static func resolve(environment: [String: String], isXCTestHost: Bool, homeDirectory: String, uid: UInt32) throws -> Root {
        if let override = environment[rootOverrideKey], !override.isEmpty {
            guard override.hasPrefix("/") else { throw ResolutionError.relativeOverride(override) }
            let directory = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
            let socket = directory.appendingPathComponent("run/\(BrandConstants.controlSocketName)").path
            guard fitsSunPath(socket) else { throw ResolutionError.overrideSocketTooLong(socket) }
            if isXCTestHost {
                let resolved = directory.resolvingSymlinksInPath().path
                let temporary = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path
                guard resolved.hasPrefix(temporary + "/") || resolved.hasPrefix("/private/tmp/") else {
                    throw ResolutionError.unsafeTestRoot
                }
            }
            return Root(directory: directory, controlSocketPath: socket, socketTier: .override)
        }
        guard !isXCTestHost else {
            throw ResolutionError.testHostWithoutOverride
        }
        guard let root = joinPOSIX(homeDirectory: homeDirectory, suffix: "Library/Application Support/\(BrandConstants.appSupportDirName)") else {
            throw ResolutionError.noHomeDirectory
        }
        let (socket, tier) = defaultSocket(homeDirectory: homeDirectory, uid: uid)
        return Root(directory: URL(fileURLWithPath: root, isDirectory: true), controlSocketPath: socket, socketTier: tier)
    }

    public static func currentUID() -> UInt32 {
        #if canImport(Darwin)
        return UInt32(Darwin.getuid())
        #else
        return 0
        #endif
    }

    public static func fitsSunPath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && path.utf8.count <= maxSunPathUTF8Bytes
    }

    static func defaultSocket(homeDirectory: String, uid: UInt32) -> (String, SocketTier) {
        let candidates: [(String, SocketTier)] = [
            ("Library/Application Support/\(BrandConstants.appSupportDirName)/run/\(BrandConstants.controlSocketName)", .applicationSupport),
            ("Library/Caches/\(BrandConstants.appSupportDirName)/\(BrandConstants.controlSocketName)", .caches),
        ]
        for (suffix, tier) in candidates {
            if let path = joinPOSIX(homeDirectory: homeDirectory, suffix: suffix),
               !path.contains("\0"), path.utf8.count < fallbackThresholdUTF8Bytes {
                return (path, tier)
            }
        }
        return ("/tmp/at-\(uid)/\(BrandConstants.controlSocketName)", .temporary)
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
