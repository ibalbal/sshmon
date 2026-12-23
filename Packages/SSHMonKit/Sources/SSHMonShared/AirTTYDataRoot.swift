import Foundation

/// The process has one storage policy. An in-memory model still has a scratch
/// path for components that require a filesystem (sockets and checkpoints).
public struct AirTTYDataRoot: Sendable {
    public let paths: AirTTYDataPaths.Root
    public let defaults: AirTTYPreferences
    public let persistenceDirectory: URL?

    public static let process: Self = {
        let paths = AirTTYDataPaths.current()
        if AirTTYProcessKind.isXCTestHost {
            return Self(paths: paths, defaults: .init(), persistenceDirectory: nil)
        }
        do {
            let defaults = paths.isOverridden
                ? try AirTTYPreferences(directory: paths.directory)
                : AirTTYPreferences(system: .standard)
            return Self(paths: paths, defaults: defaults, persistenceDirectory: paths.directory)
        } catch {
            preconditionFailure("Cannot open AirTTY preferences: \(error)")
        }
    }()

    public static func memory(defaults: AirTTYPreferences = .init()) -> Self {
        let paths = process.paths
        let parent = paths.isOverridden ? paths.directory : FileManager.default.temporaryDirectory
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        return Self(paths: .init(directory: directory, controlSocketPath: paths.controlSocketPath,
                                 socketTier: paths.socketTier), defaults: defaults, persistenceDirectory: nil)
    }

    // Keep legacy iOS sibling directories under the sandbox Application Support.
    // Overrides and ephemeral models keep every sibling inside the injected root.
    public var mobileDirectory: URL {
        allowsAppGroup ? paths.directory.deletingLastPathComponent() : paths.directory
    }

    public var mobileMeshDirectory: URL {
        mobileDirectory.appendingPathComponent(BrandConstants.iosMobileMeshDirName, isDirectory: true)
    }

    private var isProduction: Bool { persistenceDirectory != nil && !paths.isOverridden }
    public var allowsAppGroup: Bool { isProduction }

    public var snapshots: (directory: URL?, shared: Bool) {
        if allowsAppGroup, let group = WidgetSnapshotContract.sharedDirectory() {
            return (group, true)
        }
        return (persistenceDirectory?.appendingPathComponent(WidgetSnapshotContract.directoryName, isDirectory: true), false)
    }

    public var macCredentialService: String { service(BrandConstants.macBundleID + ".credentials") }
    public var iosSecretService: String { service(BrandConstants.iosBundleID + ".secrets") }

    private func service(_ name: String) -> String {
        guard !isProduction else { return name }
        let identifier = Data(paths.directory.path.utf8).base64EncodedString()
        return "\(name).isolated.\(identifier)"
    }

    public static func systemPreference(_ key: String) -> Any? {
        CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

/// Named Foundation suites still use the user's Preferences directory. Keep
/// isolated values entirely in memory or in one plist inside the override.
public final class AirTTYPreferences: @unchecked Sendable {
    private enum Backend {
        case system(UserDefaults)
        case memory
        case file(URL)
    }

    private let backend: Backend
    private let queue = DispatchQueue(label: "com.airtty.preferences")
    private var values: [String: Any] = [:]

    public init() { backend = .memory }

    fileprivate init(system: UserDefaults) { backend = .system(system) }

    init(directory: URL) throws {
        let file = directory.appendingPathComponent("preferences.plist")
        backend = .file(file)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: file.path) {
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
            guard let saved = plist as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
            values = saved
        }
    }

    public func object(forKey key: String) -> Any? {
        if case .system(let system) = backend { return system.object(forKey: key) }
        return queue.sync { values[key] }
    }

    public func set(_ value: Any?, forKey key: String) {
        if case .system(let system) = backend { return system.set(value, forKey: key) }
        queue.sync {
            values[key] = value.map { $0 as AnyObject }
            guard case .file(let file) = backend else { return }
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
                try data.write(to: file, options: .atomic)
            } catch {
                preconditionFailure("Cannot save isolated preferences: \(error)")
            }
        }
    }

    public func removeObject(forKey key: String) { set(nil, forKey: key) }
    public func string(forKey key: String) -> String? { object(forKey: key) as? String }
    public func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    public func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    public func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    public func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    public func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    public func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }

    public func synchronize() {
        if case .system(let system) = backend { system.synchronize() }
    }

    public var isolatedValues: [String: Any] { queue.sync { values } }
}
