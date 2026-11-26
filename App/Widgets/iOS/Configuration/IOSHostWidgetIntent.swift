import AppIntents
import Foundation
import SSHMonShared

struct IOSHostEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "监控主机"
    static let defaultQuery = IOSHostEntityQuery()

    var id: UUID
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct IOSHostEntityQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [IOSHostEntity] {
        let hosts = IOSWidgetCatalogLoader.loadHosts()
        return hosts.filter { identifiers.contains($0.hostID) }.map { IOSHostEntity(id: $0.hostID, name: $0.name) }
    }

    func suggestedEntities() async throws -> [IOSHostEntity] {
        IOSWidgetCatalogLoader.loadHosts().map { IOSHostEntity(id: $0.hostID, name: $0.name) }
    }
}

struct IOSHostWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "服务器监控"
    static let description = IntentDescription("选择一台服务器显示实时资源快照，点击直达主机详情。")
    @Parameter(title: "服务器") var host: IOSHostEntity?
}
