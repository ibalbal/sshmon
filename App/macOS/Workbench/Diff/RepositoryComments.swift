import Foundation
import Observation
import SSHMonCore

/// One live thread list for a workspace, independent of the panel that initiated a write.
@MainActor
@Observable
final class RepositoryComments {
    private let workspaceID: String
    private let persistence: any DiffCommentPersisting
    private let now: @Sendable () -> Int64
    private(set) var comments: [DiffReviewComment] = []
    private(set) var isSending = false
    @ObservationIgnored private var revision: UInt64 = 0

    init(workspaceID: String, persistence: any DiffCommentPersisting, now: @escaping @Sendable () -> Int64) {
        self.workspaceID = workspaceID
        self.persistence = persistence
        self.now = now
    }

    func reload() async throws {
        revision &+= 1
        let snapshot = revision
        let loaded = try await persistence.listComments(workspaceID: workspaceID)
        if snapshot == revision { comments = loaded }
    }

    func add(_ comment: DiffReviewComment) async throws {
        try await persistence.upsertComment(comment)
        revision &+= 1
        if !comments.contains(where: { $0.id == comment.id }) { comments.append(comment) }
    }

    func reply(to id: String, reply: DiffReviewReply, resolve: Bool) async throws -> Bool {
        let updated = try await persistence.appendReply(commentID: id, reply: reply, resolve: resolve)
        revision &+= 1
        guard let index = comments.firstIndex(where: { $0.id == id }) else { return false }
        if let updated {
            comments[index] = updated
        } else {
            comments[index].replies.append(reply)
            if resolve { comments[index].status = .resolved }
        }
        return true
    }

    func setStatus(_ status: DiffCommentStatus, id: String) async throws {
        try await persistence.updateStatus(ids: [id], status: status)
        revision &+= 1
        guard let index = comments.firstIndex(where: { $0.id == id }) else { return }
        comments[index].status = status
        comments[index].updatedAtUnixMs = now()
    }

    func delete(id: String) async throws {
        try await persistence.deleteComment(id: id)
        revision &+= 1
        comments.removeAll { $0.id == id }
    }

    func send(ids: [String], deliver: () async -> TerminalDeliveryResult) async throws -> TerminalDeliveryResult {
        guard !isSending else { return .rejected(.notWritable) }
        isSending = true
        defer { isSending = false }
        let result = await deliver()
        guard case .written = result else { return result }
        let sent = Set(ids)
        revision &+= 1
        for index in comments.indices where sent.contains(comments[index].id) && comments[index].status == .open {
            comments[index].status = .sentToAgent
            comments[index].updatedAtUnixMs = now()
        }
        try await persistence.updateStatus(ids: ids, status: .sentToAgent)
        revision &+= 1
        return result
    }
}
