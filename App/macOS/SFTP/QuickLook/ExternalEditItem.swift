import Foundation

struct ExternalEditItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let remotePath: String
    let fileName: String
    let localURL: URL
    let permissions: UInt32?
    var syncedCount: Int = 0
    var isSyncing: Bool = false
    var lastSyncedAt: Date?
    var lastError: String?
}
