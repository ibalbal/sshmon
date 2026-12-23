import Foundation
import SSHMonCore
import SSHMonPersistence
import SSHMonSSHMac

/// Which side of the working tree the native diff viewer compares.
enum DiffReviewScope: Equatable, Hashable, Sendable {
    case workingTree
    case staged
    case baseRef(String)

    var isStaged: Bool { self == .staged }

    var baseRef: String? {
        if case .baseRef(let ref) = self {
            let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }
}

/// One load request issued by `DiffReviewPanelState` to its injectable `DiffDocumentLoader`.
struct DiffReviewLoadRequest: Equatable, Sendable {
    let repoPath: String
    let scope: DiffReviewScope
    /// Non-nil when lazily expanding a single collapsed file whose lines were omitted.
    let expandPath: String?
}

struct DiffReviewLoadResult: Equatable, Sendable {
    let document: DiffDocument
    let truncated: Bool
}

typealias DiffDocumentLoader = @Sendable (DiffReviewLoadRequest) async throws -> DiffReviewLoadResult

/// Built-in loaders: local `/usr/bin/git` (`This Mac`) or `airtty-netd` `/v1/diff/{summary,patch}`.
enum DiffReviewLoaders {
    /// Policy used when expanding a single file on demand (never re-collapses the requested file).
    static let expandedPolicy = LargeDiffCollapsePolicy(
        maxLinesBeforeCollapse: Int.max,
        maxBytesBeforeCollapse: Int.max,
        collapseBinaryFiles: true
    )

    static func localGit(runner: any GitSourceControlRunning) -> DiffDocumentLoader {
        { request in
            let expanding = request.expandPath != nil
            let output = try await runner.diff(
                in: URL(fileURLWithPath: request.repoPath, isDirectory: true),
                baseRef: request.scope.baseRef,
                path: request.expandPath,
                staged: request.scope.isStaged,
                maxBytes: expanding ? GitSourceControlRunner.maxAllowedDiffBytes : GitSourceControlRunner.defaultMaxDiffBytes
            )
            let document = UnifiedDiffParser.parse(
                output.patch,
                policy: expanding ? expandedPolicy : .default,
                parseCollapsedLines: expanding
            )
            return DiffReviewLoadResult(document: document, truncated: output.truncated)
        }
    }

    /// Loads via the local daemon control socket: one summary call, then bounded per-file patches.
    static func meshIPC(client: MeshIPCClient, maxFiles: Int = 60) -> DiffDocumentLoader {
        { request in
            let base = request.scope.baseRef
            let staged = request.scope.isStaged
            if let path = request.expandPath {
                let patch = try await client.diffPatch(repo: request.repoPath, file: path, baseRef: base, staged: staged,
                                                       maxBytes: GitSourceControlRunner.maxAllowedDiffBytes)
                let doc = UnifiedDiffParser.parse(patch.patch, policy: expandedPolicy, parseCollapsedLines: true)
                return DiffReviewLoadResult(document: doc, truncated: patch.truncated)
            }
            let summary = try await client.diffSummary(repo: request.repoPath, baseRef: base, staged: staged)
            var files: [DiffFileDocument] = []
            var truncated = summary.truncated
            for (index, stat) in summary.files.enumerated() {
                if stat.collapsed || stat.binary || index >= maxFiles {
                    truncated = truncated || index >= maxFiles
                    files.append(placeholder(for: stat, index: index))
                    continue
                }
                let patch = try await client.diffPatch(repo: request.repoPath, file: stat.path, baseRef: base, staged: staged)
                truncated = truncated || patch.truncated
                let parsed = UnifiedDiffParser.parse(patch.patch, parseCollapsedLines: false)
                files.append(contentsOf: parsed.files.isEmpty ? [placeholder(for: stat, index: index)] : parsed.files)
            }
            return DiffReviewLoadResult(document: DiffDocument(files: files), truncated: truncated)
        }
    }

    static func placeholder(for stat: WorkbenchDiffFileStat, index: Int) -> DiffFileDocument {
        DiffFileDocument(
            id: "f\(index):\(stat.path)",
            path: stat.path,
            oldPath: stat.oldPath,
            status: stat.status,
            additions: stat.additions,
            deletions: stat.deletions,
            isBinary: stat.binary,
            isCollapsedByDefault: true,
            linesOmittedDueToCollapse: !stat.binary,
            rawByteCount: 0,
            hunks: []
        )
    }
}

/// Anchor describing where a new inline comment is being composed.
struct DiffCommentAnchor: Equatable, Hashable, Sendable {
    let filePath: String
    let side: DiffCommentSide
    let line: Int
    let anchorText: String

    var key: String { DiffCommentAnchor.key(filePath: filePath, side: side, line: line) }

    static func key(filePath: String, side: DiffCommentSide, line: Int) -> String {
        "\(filePath)|\(side.rawValue)|\(line)"
    }
}

/// Pre-flattened virtualized row consumed by `DiffReviewView`'s `LazyVStack`.
struct DiffReviewRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case fileHeader(DiffFileDocument, isFolded: Bool)
        case collapsedBanner(DiffFileDocument)
        case binaryCard(DiffFileDocument)
        case hunkHeader(DiffHunk)
        case unifiedLine(DiffLine, language: DiffLanguage)
        case splitLine(SideBySideDiffRow, language: DiffLanguage)
        case comment(DiffReviewComment)
        case composer(DiffCommentAnchor)
    }

    let id: String
    let filePath: String
    let kind: Kind
}

/// Async persistence boundary for line-level review comments (SQLite `diff_comments` in production).
protocol DiffCommentPersisting: Sendable {
    func listComments(workspaceID: String) async throws -> [DiffReviewComment]
    func upsertComment(_ comment: DiffReviewComment) async throws
    func appendReply(commentID: String, reply: DiffReviewReply, resolve: Bool) async throws -> DiffReviewComment?
    func updateStatus(ids: [String], status: DiffCommentStatus) async throws
    func deleteComment(id: String) async throws
}

/// `WorkspaceStore+DiffComments` adapter (SQLite schema v2 `diff_comments`).
struct WorkspaceStoreDiffCommentPersistence: DiffCommentPersisting {
    let store: WorkspaceStore

    func listComments(workspaceID: String) async throws -> [DiffReviewComment] {
        try await store.listDiffComments(workspaceID: workspaceID).map(Self.comment(from:))
    }

    func upsertComment(_ comment: DiffReviewComment) async throws {
        try await store.upsertDiffComment(Self.record(from: comment))
    }

    func appendReply(commentID: String, reply: DiffReviewReply, resolve: Bool) async throws -> DiffReviewComment? {
        let mapped = WorkspaceDiffCommentReply(
            id: reply.id, author: reply.author, body: reply.body, createdAtUnixMs: reply.createdAtUnixMs
        )
        return try await store.appendDiffCommentReply(id: commentID, reply: mapped, markResolved: resolve)
            .map(Self.comment(from:))
    }

    func updateStatus(ids: [String], status: DiffCommentStatus) async throws {
        let mapped = WorkspaceDiffCommentStatus(rawValue: status.rawValue) ?? .open
        _ = try await store.updateDiffCommentStatus(ids: ids, status: mapped)
    }

    func deleteComment(id: String) async throws {
        _ = try await store.deleteDiffComment(id: id)
    }

    static func comment(from record: WorkspaceDiffCommentRecord) -> DiffReviewComment {
        DiffReviewComment(
            id: record.id,
            workspaceId: record.workspaceID,
            filePath: record.filePath,
            side: DiffCommentSide(rawValue: record.side.rawValue) ?? .new,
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

    static func record(from comment: DiffReviewComment) -> WorkspaceDiffCommentRecord {
        WorkspaceDiffCommentRecord(
            id: comment.id,
            workspaceID: comment.workspaceId,
            filePath: comment.filePath,
            side: WorkspaceDiffCommentSide(rawValue: comment.side.rawValue) ?? .new,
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
}

/// Volatile fallback used when the SQLite workspace store is unavailable (demo / tests).
actor InMemoryDiffCommentPersistence: DiffCommentPersisting {
    private var storage: [String: DiffReviewComment] = [:]

    func listComments(workspaceID: String) async throws -> [DiffReviewComment] {
        storage.values.filter { $0.workspaceId == workspaceID }.sorted { $0.createdAtUnixMs < $1.createdAtUnixMs }
    }

    func upsertComment(_ comment: DiffReviewComment) async throws { storage[comment.id] = comment }

    func appendReply(commentID: String, reply: DiffReviewReply, resolve: Bool) async throws -> DiffReviewComment? {
        guard var existing = storage[commentID] else { return nil }
        if !existing.replies.contains(where: { $0.id == reply.id }) { existing.replies.append(reply) }
        if resolve { existing.status = .resolved }
        existing.updatedAtUnixMs = max(existing.updatedAtUnixMs, reply.createdAtUnixMs)
        storage[commentID] = existing
        return existing
    }

    func updateStatus(ids: [String], status: DiffCommentStatus) async throws {
        for id in ids { storage[id]?.status = status }
    }

    func deleteComment(id: String) async throws { storage[id] = nil }
}
