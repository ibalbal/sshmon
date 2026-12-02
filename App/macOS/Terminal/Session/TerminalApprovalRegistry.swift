import Foundation
import Observation
import SSHMonCore

/// Tracks active `.waitingApproval` AI CLI terminal panes across workspaces, floating panels,
/// and split panes so Monitor Dock, Floating Capsule, and Host Panels can surface an actionable
/// `"AI 待拍板 · 点击处理"` badge with zero 1Hz metric observation overhead.
@MainActor
@Observable
final class TerminalApprovalRegistry {
    struct Entry: Identifiable, Equatable, Sendable {
        let paneID: UUID
        let rootTabID: UUID
        let serverID: UUID
        var serverTitle: String
        var topic: String
        var updatedAt: Date

        var id: UUID { paneID }
    }

    static let shared = TerminalApprovalRegistry()

    private(set) var entries: [Entry] = []
    @ObservationIgnored var onFocusEntry: ((Entry) -> Void)?

    init() {}

    var hasPendingApprovals: Bool {
        !entries.isEmpty
    }

    func sync(session: SSHTerminalSession) {
        if session.tabActivityState == .waitingApproval {
            let rootTabID = session.owningSplitContainer?.primarySessionID ?? session.id
            let next = Entry(
                paneID: session.id,
                rootTabID: rootTabID,
                serverID: session.server.id,
                serverTitle: session.tabServerTitle,
                topic: session.activeCommand,
                updatedAt: Date()
            )
            if let existingIdx = entries.firstIndex(where: { $0.paneID == session.id }) {
                let current = entries[existingIdx]
                if current.rootTabID != next.rootTabID
                    || current.serverID != next.serverID
                    || current.serverTitle != next.serverTitle
                    || current.topic != next.topic {
                    entries[existingIdx] = next
                }
            } else {
                entries.insert(next, at: 0)
            }
        } else {
            remove(paneID: session.id)
        }
    }

    func remove(paneID: UUID) {
        if entries.contains(where: { $0.paneID == paneID }) {
            entries.removeAll { $0.paneID == paneID }
        }
    }

    func removeAllForTesting() {
        entries.removeAll()
    }

    func firstEntry(for serverID: UUID? = nil) -> Entry? {
        if let serverID {
            return entries.first { $0.serverID == serverID }
        }
        return entries.first
    }

    func count(for serverID: UUID? = nil) -> Int {
        if let serverID {
            return entries.filter { $0.serverID == serverID }.count
        }
        return entries.count
    }

    @discardableResult
    func activate(for serverID: UUID? = nil) -> Bool {
        guard let target = firstEntry(for: serverID) ?? firstEntry(for: nil) else {
            return false
        }
        onFocusEntry?(target)
        return true
    }
}
