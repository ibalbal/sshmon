import Foundation

/// Shared display contract. This target has no SSH, Keychain or SQLite dependency.
public enum WidgetSnapshotContract {
    public static let kind = "SSHMonHost"
    public static let fleetKind = "SSHMonFleet"
    public static let appGroupInfoKey = "SSHMonAppGroup"
    public static let directoryName = "Snapshots"
    public static let maximumBytes = 262_144
    public static let maximumHosts = 128
    public static let maximumAge: TimeInterval = 90
    public static let reloadInterval: TimeInterval = 300

    public static func configuredGroup(in bundle: Bundle = .main) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String else { return nil }
        let group = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !group.isEmpty, !group.contains("$("), !group.contains("${") else { return nil }
        return group
    }

    public static func sharedDirectory(in bundle: Bundle = .main) -> URL? {
        guard let group = configuredGroup(in: bundle),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return container.appendingPathComponent(directoryName, isDirectory: true)
    }

    public static func hostURL(_ id: UUID) -> URL {
        URL(string: "\(BrandConstants.urlSchemePrefix)host/\(id.uuidString.lowercased())")!
    }

    /// URLs only identify an existing panel. They carry no connection parameters.
    public static func hostID(from url: URL) -> UUID? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == BrandConstants.urlScheme, parts.host == "host",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        let components = parts.path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components[0].isEmpty else { return nil }
        return UUID(uuidString: String(components[1]))
    }

    /// Nil values, clock reversal and missing sample intervals break a curve.
    /// Defaults match 1 Hz local sampling; 15 s cloud feeds should pass
    /// `window: 180, maxGap: 45` so sparse samples still join into a line.
    public static func segments(
        _ points: [SnapshotPoint],
        endingAt end: Date,
        window: TimeInterval = 60,
        maxGap: TimeInterval = 6
    ) -> [[SnapshotPoint]] {
        var result: [[SnapshotPoint]] = [], current: [SnapshotPoint] = []
        for point in points.suffix(HostSnapshot.maximumCurvePoints) {
            guard point.sampledAt >= end.addingTimeInterval(-window), point.sampledAt <= end else { continue }
            if let last = current.last, point.sampledAt.timeIntervalSince(last.sampledAt) > maxGap || point.sampledAt <= last.sampledAt {
                if !current.isEmpty { result.append(current) }; current = []
            }
            guard let value = point.value, value.isFinite, (0...100).contains(value) else {
                if !current.isEmpty { result.append(current) }; current = []; continue
            }
            current.append(point)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

public enum WidgetSnapshotReadError: Error { case invalidDirectory, invalidSnapshot }

/// Read-only reader rooted in the caller's entitled shared container. It never
/// searches Application Support or follows symlinks, and limits hosts and bytes.
public struct WidgetSnapshotReader: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func catalog() throws -> [HostSnapshot] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw WidgetSnapshotReadError.invalidDirectory }
        guard let enumerator = files.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { throw WidgetSnapshotReadError.invalidDirectory }
        var snapshots: [HostSnapshot] = []
        // Bound directory inspection as well as successful decodes.
        for _ in 0..<1_024 {
            guard let url = enumerator.nextObject() as? URL else { break }
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  url.lastPathComponent == id.uuidString.lowercased() + ".json" else { continue }
            if let snapshot = try? read(hostID: id) { snapshots.append(snapshot) }
            if snapshots.count == WidgetSnapshotContract.maximumHosts { break }
        }
        return snapshots.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.hostID.uuidString < $1.hostID.uuidString : order == .orderedAscending
        }
    }

    public func read(hostID: UUID) throws -> HostSnapshot {
        let url = directory.appendingPathComponent(hostID.uuidString.lowercased() + ".json")
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= WidgetSnapshotContract.maximumBytes else { throw WidgetSnapshotReadError.invalidSnapshot }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: WidgetSnapshotContract.maximumBytes + 1) ?? Data()
        guard data.count <= WidgetSnapshotContract.maximumBytes else { throw WidgetSnapshotReadError.invalidSnapshot }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(HostSnapshot.self, from: data)
        guard snapshot.isValid, snapshot.hostID == hostID else { throw WidgetSnapshotReadError.invalidSnapshot }
        return snapshot
    }
}
