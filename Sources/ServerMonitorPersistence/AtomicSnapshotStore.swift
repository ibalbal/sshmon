import Foundation
import ServerMonitorShared

public enum SnapshotStoreError: Error, LocalizedError, Sendable {
    case invalidSnapshot, invalidDirectory, oversizedSnapshot
    public var errorDescription: String? {
        switch self {
        case .invalidSnapshot: return "小组件快照格式无效。"
        case .invalidDirectory: return "共享快照目录不可用。"
        case .oversizedSnapshot: return "小组件快照超过大小上限。"
        }
    }
}

/// The caller supplies a real App Group URL when available. No silent fallback to
/// the host app's private directory is possible in a sandboxed widget.
public actor AtomicSnapshotStore {
    public static let maximumSnapshotBytes = 262_144
    private let directory: URL
    private let files = FileManager.default

    public init(directory: URL) throws {
        self.directory = directory
        if FileManager.default.fileExists(atPath: directory.path) {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw SnapshotStoreError.invalidDirectory }
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }

    public func write(_ snapshot: HostSnapshot) throws {
        guard snapshot.isValid else { throw SnapshotStoreError.invalidSnapshot }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumSnapshotBytes else { throw SnapshotStoreError.oversizedSnapshot }
        let destination = url(for: snapshot.hostID)
        // Foundation's atomic write replaces the whole file, preventing partially
        // written JSON while a WidgetKit process reads the previous snapshot.
        try data.write(to: destination, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    public func read(hostID: UUID) throws -> HostSnapshot? {
        let source = url(for: hostID)
        guard files.fileExists(atPath: source.path) else { return nil }
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SnapshotStoreError.invalidSnapshot }
        guard (values.fileSize ?? Int.max) <= Self.maximumSnapshotBytes else { throw SnapshotStoreError.oversizedSnapshot }
        let data = try Data(contentsOf: source)
        guard data.count <= Self.maximumSnapshotBytes else { throw SnapshotStoreError.oversizedSnapshot }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(HostSnapshot.self, from: data)
        guard snapshot.isValid, snapshot.hostID == hostID else { throw SnapshotStoreError.invalidSnapshot }
        return snapshot
    }

    public func catalog() throws -> [HostSnapshot] {
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        // A malformed individual host does not hide all other widgets. Limit
        // scanning so a damaged or externally populated directory is bounded.
        return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(1_024).compactMap { entry in
            guard entry.pathExtension == "json", let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent) else { return nil }
            return try? read(hostID: id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func remove(hostID: UUID) throws {
        let target = url(for: hostID)
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
    }

    private func url(for id: UUID) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".json") }
}
