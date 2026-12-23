import Foundation
import SSHMonShared

enum IOSWidgetCatalogLoader {
    /// The App Group catalog is authoritative. Per-host `Snapshots/<uuid>.json` mirrors are only a
    /// fallback when no catalog file exists at all — an explicitly empty catalog means every server
    /// was removed, so stale mirrors must never resurrect deleted ("zombie") hosts.
    static func loadHosts() -> [HostSnapshot] {
        if let catalog = MobileAppGroupCache.loadCatalog(dataRoot: .process, allowLocalFallback: false) {
            return catalog.hosts
        }
        if let dir = MobileAppGroupCache.containerDirectory(dataRoot: .process, allowLocalFallback: false)?
            .appendingPathComponent(WidgetSnapshotContract.directoryName, isDirectory: true),
           let snapshots = try? WidgetSnapshotReader(directory: dir).catalog() {
            return snapshots
        }
        return []
    }
}
