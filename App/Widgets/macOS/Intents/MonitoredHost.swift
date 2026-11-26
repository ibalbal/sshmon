import AppIntents
import Foundation

struct MonitoredHost: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "服务器"
    static let defaultQuery = HostQuery()
    var id: UUID
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}
