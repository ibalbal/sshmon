import AppIntents
import Foundation

struct HostQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [MonitoredHost] {
        WidgetSnapshotCatalog.load().hosts
            .filter { identifiers.contains($0.hostID) }
            .map { MonitoredHost(id: $0.hostID, name: $0.name) }
    }

    func suggestedEntities() async throws -> [MonitoredHost] {
        WidgetSnapshotCatalog.load().hosts.map { MonitoredHost(id: $0.hostID, name: $0.name) }
    }
}
