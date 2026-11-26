import Foundation

public struct DeepLinkAlertPayload: Equatable, Sendable, Identifiable {
    public var id: UUID = UUID()
    public var hostID: UUID
    public var hostName: String
    public var metric: String
    public var kind: String
    public var receivedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        hostID: UUID,
        hostName: String,
        metric: String,
        kind: String,
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.hostName = hostName
        self.metric = metric
        self.kind = kind
        self.receivedAt = receivedAt
    }
}
