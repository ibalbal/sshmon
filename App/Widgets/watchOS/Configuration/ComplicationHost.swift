import AppIntents
import Foundation
import SSHMonShared

struct ComplicationHost: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "服务器"
    static let defaultQuery = ComplicationHostQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
    var hostID: UUID? { WatchSyncContract.parseComplicationHostID(id) }
}

struct ComplicationHostQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ComplicationHost] {
        let available = WatchConnection.cached()?.hosts ?? []
        // Keep removed hosts identifiable so a widget never silently switches machines,
        // while seamlessly resolving legacy "mac:<uuid>" / "server:<uuid>" complication IDs.
        return identifiers.compactMap { rawID in
            guard let uuid = WatchSyncContract.parseComplicationHostID(rawID) else { return nil }
            if let found = available.first(where: { $0.hostID == uuid }) {
                return ComplicationHost(id: rawID, name: found.name)
            }
            return ComplicationHost(id: rawID, name: "服务器已移除")
        }
    }

    func suggestedEntities() async throws -> [ComplicationHost] { Self.all() }

    static func all() -> [ComplicationHost] {
        (WatchConnection.cached()?.hosts ?? []).map {
            ComplicationHost(id: $0.hostID.uuidString, name: $0.name)
        }
    }
}
