import Foundation
import SSHMonCore
import SSHMonPersistence

/// Serialized persistence for `MobileDiffReviewStore`: every mutation is chained onto `persistTail`
/// so writes land in order without blocking the main actor.
extension MobileDiffReviewStore {
    private struct JSONEnvelope: Codable, Sendable {
        var version: Int
        var workspaceId: String
        var comments: [DiffReviewComment]
    }

    nonisolated static let maxJSONFileBytes = 2 * 1024 * 1024

    /// Loads previously persisted comments for `workspaceID` (no-op for `.memory`).
    func loadPersistedComments() async {
        guard !didLoadComments else { return }
        if let task = commentLoadTask {
            let loaded = await task.value
            if !didLoadComments {
                replaceAllComments(loaded)
                didLoadComments = true
                commentLoadTask = nil
            }
            return
        }
        let workspaceID = self.workspaceID
        let backend = self.backend
        let task = Task { [weak self] () -> [DiffReviewComment] in
            switch backend {
            case .memory: return []
            case .jsonFile(let url):
                return await Task.detached(priority: .utility) {
                    guard let data = MobileSecureJSONFile.read(url, maxBytes: Self.maxJSONFileBytes),
                          let envelope = try? JSONDecoder().decode(JSONEnvelope.self, from: data),
                          envelope.workspaceId == workspaceID else { return [] }
                    return envelope.comments
                }.value
            case .workspace(let store):
                do { return try await store.listDiffComments(workspaceID: workspaceID).map(Self.comment(from:)) }
                catch { self?.recordPersistenceError(String(describing: error)); return [] }
            }
        }
        commentLoadTask = task
        let loaded = await task.value
        if !didLoadComments { replaceAllComments(loaded) }
        didLoadComments = true
        commentLoadTask = nil
    }

    /// Use the identical encoding and limit as the writer, before accepting any mutation.
    func acceptsSnapshot(_ candidate: [DiffReviewComment]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if case .workspace = backend {
            for comment in candidate {
                guard comment.filePath.utf8.count <= WorkspaceStore.maxDiffCommentFilePathBytes,
                      let replies = try? encoder.encode(Self.record(from: comment).replies),
                      replies.count <= WorkspaceStore.maxRepliesJSONBytes else {
                    recordPersistenceError(String(localized: "批注存储空间不足，请删除部分批注后重试"))
                    return false
                }
            }
        }
        let envelope = JSONEnvelope(version: 1, workspaceId: workspaceID, comments: candidate)
        guard let data = try? encoder.encode(envelope), data.count <= Self.maxJSONFileBytes else {
            recordPersistenceError(String(localized: "批注存储空间不足，请删除部分批注后重试"))
            return false
        }
        return true
    }

    /// Awaits every queued write (used by verification checks and teardown).
    func flushPersistence() async {
        await persistTail?.value
    }

    func persist(_ comment: DiffReviewComment) {
        switch backend {
        case .memory:
            return
        case .jsonFile(let url):
            enqueueJSONSnapshot(url: url)
        case .workspace(let store):
            let record = Self.record(from: comment)
            enqueue { [weak self] in
                do {
                    try await store.upsertDiffComment(record)
                    await self?.recordPersistenceError(nil)
                } catch {
                    await self?.recordPersistenceError(String(describing: error))
                }
            }
        }
    }

    func persistDeletion(id: String) {
        switch backend {
        case .memory:
            return
        case .jsonFile(let url):
            enqueueJSONSnapshot(url: url)
        case .workspace(let store):
            enqueue { [weak self] in
                do {
                    _ = try await store.deleteDiffComment(id: id)
                } catch {
                    await self?.recordPersistenceError(String(describing: error))
                }
            }
        }
    }

    private func enqueueJSONSnapshot(url: URL) {
        let maxBytes = Self.maxJSONFileBytes
        enqueue { [weak self] in
            guard let self else { return }
            await self.loadPersistedComments()
            let envelope = await self.snapshotEnvelope()
            let failure: String? = await Task.detached(priority: .utility) {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    let data = try encoder.encode(envelope)
                    try MobileSecureJSONFile.write(data, to: url, maxBytes: maxBytes)
                    return nil
                } catch {
                    return String(describing: error)
                }
            }.value
            await self.recordPersistenceError(failure)
        }
    }

    private func snapshotEnvelope() -> JSONEnvelope {
        JSONEnvelope(version: 1, workspaceId: workspaceID, comments: comments)
    }

    private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = persistTail
        persistTail = Task {
            await previous?.value
            await operation()
        }
    }

    // MARK: - WorkspaceStore Mapping

    nonisolated static func record(from comment: DiffReviewComment) -> WorkspaceDiffCommentRecord {
        WorkspaceDiffCommentRecord(
            id: comment.id,
            workspaceID: comment.workspaceId,
            filePath: comment.filePath,
            side: comment.side == .old ? .old : .new,
            startLine: comment.startLine,
            endLine: comment.endLine,
            anchorText: comment.anchorText,
            body: comment.body,
            status: WorkspaceDiffCommentStatus(rawValue: comment.status.rawValue) ?? .open,
            replies: comment.replies.map {
                WorkspaceDiffCommentReply(id: $0.id, author: $0.author, body: $0.body, createdAtUnixMs: $0.createdAtUnixMs)
            },
            createdAtMs: comment.createdAtUnixMs,
            updatedAtMs: comment.updatedAtUnixMs
        )
    }

    nonisolated static func comment(from record: WorkspaceDiffCommentRecord) -> DiffReviewComment {
        DiffReviewComment(
            id: record.id,
            workspaceId: record.workspaceID,
            filePath: record.filePath,
            side: record.side == .old ? .old : .new,
            startLine: record.startLine,
            endLine: record.endLine,
            anchorText: record.anchorText,
            body: record.body,
            status: DiffCommentStatus(rawValue: record.status.rawValue) ?? .open,
            createdAtUnixMs: record.createdAtMs,
            updatedAtUnixMs: record.updatedAtMs,
            replies: record.replies.map {
                DiffReviewReply(id: $0.id, author: $0.author, body: $0.body, createdAtUnixMs: $0.createdAtUnixMs)
            }
        )
    }
}
