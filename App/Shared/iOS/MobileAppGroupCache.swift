import Foundation
import SSHMonShared
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Shared HostSnapshotCatalog cache in the iOS App Group (`$(SSHMON_IOS_GROUP)` / `IOSAppGroup`),
/// with automatic Application Support fallback for unsigned Simulator development runs.
public enum MobileAppGroupCache {
    public static let appGroupInfoKey = "IOSAppGroup"
    public static let catalogFileName = "ios-host-snapshot-catalog-v1.json"

    public static func configuredGroup(in bundle: Bundle = .main) -> String? {
        for key in [appGroupInfoKey, WidgetSnapshotContract.appGroupInfoKey] {
            if let raw = bundle.object(forInfoDictionaryKey: key) as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !trimmed.contains("$(") && !trimmed.contains("${") {
                    return trimmed
                }
            }
        }
        return nil
    }

    public static func containerDirectory(dataRoot: AirTTYDataRoot, in bundle: Bundle = .main, allowLocalFallback: Bool = true) -> URL? {
        if dataRoot.allowsAppGroup, let group = configuredGroup(in: bundle),
           let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return shared
        }
        guard allowLocalFallback else { return nil }
        return dataRoot.mobileDirectory
            .appendingPathComponent(BrandConstants.iosSharedFallbackDirName, isDirectory: true)
    }

    public static func loadCatalog(dataRoot: AirTTYDataRoot, in bundle: Bundle = .main, allowLocalFallback: Bool = true) -> HostSnapshotCatalog? {
        guard let dir = containerDirectory(dataRoot: dataRoot, in: bundle, allowLocalFallback: allowLocalFallback) else { return nil }
        let fileURL = dir.appendingPathComponent(catalogFileName)
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: HostSnapshotCatalog.maximumBytes + 1),
              data.count <= HostSnapshotCatalog.maximumBytes else { return nil }
        return try? HostSnapshotCatalog.decode(data)
    }

    public static func saveCatalog(_ catalog: HostSnapshotCatalog, dataRoot: AirTTYDataRoot, in bundle: Bundle = .main, reloadWidgets: Bool = true) {
        guard catalog.isValid,
              let data = try? catalog.encoded(),
              let dir = containerDirectory(dataRoot: dataRoot, in: bundle, allowLocalFallback: true) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(catalogFileName)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        // Also mirror individual HostSnapshot files in Snapshots/ for WidgetSnapshotReader compatibility
        let snapshotsDir = dir.appendingPathComponent(WidgetSnapshotContract.directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: snapshotsDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var keptFileNames = Set<String>()
        for host in catalog.hosts where host.isValid {
            let fileName = host.hostID.uuidString.lowercased() + ".json"
            if let hostData = try? encoder.encode(host), hostData.count <= WidgetSnapshotContract.maximumBytes {
                let hostURL = snapshotsDir.appendingPathComponent(fileName)
                try? hostData.write(to: hostURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                keptFileNames.insert(fileName)
            }
        }
        pruneStaleSnapshots(in: snapshotsDir, keeping: keptFileNames)

        if reloadWidgets {
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        }
    }

    /// Removes `<uuid>.json` mirrors for servers that are no longer in the catalog so deleted hosts
    /// never linger (or get resurrected) in widgets that read `Snapshots/` directly.
    static func pruneStaleSnapshots(in snapshotsDir: URL, keeping keptFileNames: Set<String>) {
        let files = FileManager.default
        guard let contents = try? files.contentsOfDirectory(
            at: snapshotsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in contents where url.pathExtension == "json" && !keptFileNames.contains(url.lastPathComponent) {
            guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { continue }
            try? files.removeItem(at: url)
        }
    }

    public static func clear(dataRoot: AirTTYDataRoot, in bundle: Bundle = .main) {
        guard let dir = containerDirectory(dataRoot: dataRoot, in: bundle, allowLocalFallback: true) else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(catalogFileName))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(WidgetSnapshotContract.directoryName))
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
