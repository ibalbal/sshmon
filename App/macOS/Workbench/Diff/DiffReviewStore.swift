import Foundation
import Observation
import SSHMonCore

/// Shared dependencies. Each window owns its repository selection, drafts and pending confirmations.
@MainActor
final class DiffReviewStore {
    let authorName: String
    let diffLoader: DiffDocumentLoader
    private let persistence: any DiffCommentPersisting
    private var repositories: [String: RepositoryComments] = [:]
    let nowUnixMs: @Sendable () -> Int64

    init(
        diffLoader: @escaping DiffDocumentLoader,
        persistence: any DiffCommentPersisting = InMemoryDiffCommentPersistence(),
        authorName: String = "me",
        nowUnixMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.diffLoader = diffLoader
        self.persistence = persistence
        self.authorName = authorName
        self.nowUnixMs = nowUnixMs
    }

    fileprivate func repository(for workspaceID: String) -> RepositoryComments {
        if let existing = repositories[workspaceID] { return existing }
        let repository = RepositoryComments(workspaceID: workspaceID, persistence: persistence, now: nowUnixMs)
        repositories[workspaceID] = repository
        return repository
    }

    func makePanel() -> DiffReviewPanelState { DiffReviewPanelState(data: self) }
}

/// Pure `@Observable` coordinator for the native virtualized Diff review drawer:
/// loads `DiffDocument`s through an injectable loader, pre-flattens virtualized rows for
/// unified / side-by-side modes, lazily expands collapsed large files, persists line-level
/// comments, and injects sanitized open notes into the active terminal.
@MainActor
@Observable
final class DiffReviewPanelState {
    static let maxNotesPerSend = 50
    static let maxAnchorTextScalars = 400

    var renderMode: DiffRenderMode = .unified
    private(set) var scope: DiffReviewScope = .workingTree
    var baseRefDraft = ""
    private(set) var repoPath: String?
    private(set) var workspaceID: String?
    private(set) var document: DiffDocument = .empty
    private(set) var isTruncated = false
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var expandedPaths: Set<String> = []
    private(set) var expandingPaths: Set<String> = []
    private(set) var foldedPaths: Set<String> = []
    private var repository: RepositoryComments?
    private var excludedCommentIDs: Set<String> = []
    var comments: [DiffReviewComment] { repository?.comments ?? [] }
    var selectedCommentIDs: Set<String> { Set(selectedOpenComments.map(\.id)) }
    private(set) var activeComposer: DiffCommentAnchor?
    var fileHeaderRowIDs: [String: String] {
        document.files.reduce(into: [:]) { $0[$1.path] = "\($1.id)#hdr" }
    }
    var isSendingNotes: Bool { repository?.isSending ?? false }
    var lastError: String?
    var statusNotice: String?

    /// Captures the active terminal's `TerminalWriteTarget` so callers can bind a target synchronously
    /// at click time before any async `Task` or focus change (`P2-0506-confirm-target`).
    @ObservationIgnored var captureActiveWriteTarget: (@MainActor () -> TerminalWriteTarget?)?
    /// Delivers text strictly to a previously captured `TerminalWriteTarget`.
    @ObservationIgnored var sendToBoundTarget: (@MainActor (String, TerminalWriteTarget) async -> TerminalDeliveryResult)?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var splitRowCache: [String: [SideBySideDiffRow]] = [:]

    let data: DiffReviewStore

    init(data: DiffReviewStore) {
        self.data = data
    }

    // MARK: - Derived State

    var openComments: [DiffReviewComment] { comments.filter { $0.status == .open } }

    /// Open comments currently selected for the batch `发送 N 条批注给 Agent` action.
    var selectedOpenComments: [DiffReviewComment] {
        openComments.filter { !excludedCommentIDs.contains($0.id) }
    }

    var pendingSendCount: Int { min(selectedOpenComments.count, Self.maxNotesPerSend) }

    var hasTerminalDeliveryWiring: Bool {
        captureActiveWriteTarget != nil && sendToBoundTarget != nil
    }

    var isCleanTree: Bool { hasLoaded && document.isEmpty && lastError == nil }

    func isCollapsed(_ file: DiffFileDocument) -> Bool {
        (file.isCollapsedByDefault || file.linesOmittedDueToCollapse) && !expandedPaths.contains(file.path)
    }

    func comments(forFile path: String) -> [DiffReviewComment] {
        comments.filter { $0.filePath == path }
    }

    // MARK: - Loading

    /// Points the store at a repository; resets state (and bumps generation) only when it changes.
    func configure(repoPath: String?, workspaceID: String?) {
        guard repoPath != self.repoPath || workspaceID != self.workspaceID else { return }
        generation &+= 1
        self.repoPath = repoPath
        self.workspaceID = workspaceID
        document = .empty
        repository = workspaceID.map(data.repository(for:))
        excludedCommentIDs = []
        expandedPaths = []
        expandingPaths = []
        foldedPaths = []
        activeComposer = nil
        hasLoaded = false
        isTruncated = false
        isLoading = false
        lastError = nil
        statusNotice = nil
        splitRowCache = [:]
    }

    func setScope(_ next: DiffReviewScope) async {
        guard next != scope else { return }
        scope = next
        await reload()
    }

    func toggleStaged() async {
        await setScope(scope == .staged ? .workingTree : .staged)
    }

    func applyBaseRefDraft() async {
        let trimmed = baseRefDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        await setScope(trimmed.isEmpty ? .workingTree : .baseRef(trimmed))
    }

    func reload() async {
        guard let repoPath else { return }
        generation &+= 1
        let gen = generation
        isLoading = true
        lastError = nil
        defer { if gen == generation { isLoading = false } }
        do {
            let result = try await data.diffLoader(DiffReviewLoadRequest(repoPath: repoPath, scope: scope, expandPath: nil))
            guard gen == generation else { return }
            document = result.document
            isTruncated = result.truncated
            expandedPaths = []
            expandingPaths = []
            splitRowCache = [:]
            hasLoaded = true
            try await repository?.reload()
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            lastError = SourceControlErrorFormatter.message(for: error)
            hasLoaded = true
        }
    }

    /// Lazily expands a collapsed large file, fetching its full patch only when lines were omitted.
    func expandFile(path: String) async {
        guard let repoPath, let file = document.files.first(where: { $0.path == path }), !file.isBinary else { return }
        if !file.hunks.isEmpty {
            expandedPaths.insert(path)
            return
        }
        guard !expandingPaths.contains(path) else { return }
        let gen = generation
        expandingPaths.insert(path)
        defer { if gen == generation { expandingPaths.remove(path) } }
        do {
            let result = try await data.diffLoader(DiffReviewLoadRequest(repoPath: repoPath, scope: scope, expandPath: path))
            guard gen == generation, let index = document.files.firstIndex(where: { $0.path == path }) else { return }
            guard let full = result.document.files.first(where: { $0.path == path }) ?? result.document.files.first else {
                lastError = "无法展开 \(path)：未返回补丁内容。"
                return
            }
            var files = document.files
            let original = files[index]
            files[index] = DiffFileDocument(
                id: original.id, path: original.path, oldPath: full.oldPath ?? original.oldPath,
                status: original.status, additions: result.truncated ? original.additions : full.additions,
                deletions: result.truncated ? original.deletions : full.deletions,
                isBinary: full.isBinary, isCollapsedByDefault: original.isCollapsedByDefault,
                linesOmittedDueToCollapse: result.truncated || full.linesOmittedDueToCollapse,
                rawByteCount: max(original.rawByteCount, full.rawByteCount),
                hunks: full.hunks, language: original.language
            )
            isTruncated = isTruncated || result.truncated
            document = DiffDocument(files: files)
            splitRowCache[original.id] = nil
            expandedPaths.insert(path)
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            lastError = SourceControlErrorFormatter.message(for: error)
        }
    }

    func toggleFold(path: String) {
        if foldedPaths.contains(path) { foldedPaths.remove(path) } else { foldedPaths.insert(path) }
    }

    // MARK: - Comments

    func beginComment(at anchor: DiffCommentAnchor) {
        activeComposer = anchor
    }

    func cancelComposer() {
        guard activeComposer != nil else { return }
        activeComposer = nil
    }

    @discardableResult
    func submitComment(body rawBody: String) async -> Bool {
        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let anchor = activeComposer, let workspaceID, let repository else { return false }
        let gen = generation
        let comment = DiffReviewComment(
            workspaceId: workspaceID,
            filePath: anchor.filePath,
            side: anchor.side,
            startLine: anchor.line,
            anchorText: String(String.UnicodeScalarView(anchor.anchorText.unicodeScalars.prefix(Self.maxAnchorTextScalars))),
            body: body,
            createdAtUnixMs: data.nowUnixMs()
        )
        do {
            try await repository.add(comment)
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
            return false
        }
        guard gen == generation else { return false }
        if activeComposer == anchor { activeComposer = nil }
        return true
    }

    @discardableResult
    func reply(to commentID: String, body rawBody: String, resolve: Bool = false) async -> Bool {
        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let repository, comments.contains(where: { $0.id == commentID }) else { return false }
        let gen = generation
        let reply = DiffReviewReply(author: data.authorName, body: body, createdAtUnixMs: data.nowUnixMs())
        do {
            let saved = try await repository.reply(to: commentID, reply: reply, resolve: resolve)
            return gen == generation && saved
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
            return false
        }
    }

    func setStatus(_ status: DiffCommentStatus, for commentID: String) async {
        guard let repository, let index = comments.firstIndex(where: { $0.id == commentID }), comments[index].status != status else { return }
        let gen = generation
        do {
            try await repository.setStatus(status, id: commentID)
            if gen == generation, status == .open { excludedCommentIDs.remove(commentID) }
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
        }
    }

    func deleteComment(id commentID: String) async {
        let gen = generation
        do {
            try await repository?.delete(id: commentID)
            if gen == generation { excludedCommentIDs.remove(commentID) }
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
        }
    }

    func toggleSelection(_ commentID: String) {
        if !excludedCommentIDs.insert(commentID).inserted { excludedCommentIDs.remove(commentID) }
    }

    /// Packs selected open comments via `DiffAgentNoteFormatter` (ANSI / bracketed-paste safe) and
    /// injects them strictly into the caller-captured `boundTarget`. Comments flip to `.sentToAgent`
    /// strictly on confirmed delivery.
    @discardableResult
    func sendOpenNotesToAgent(boundTarget: TerminalWriteTarget) async -> Bool {
        guard let repository, !isSendingNotes else { return false }
        guard let sendToBoundTarget else {
            lastError = "没有可投递的终端。"
            return false
        }
        let batch = Array(Self.sortedForAgent(selectedOpenComments).prefix(Self.maxNotesPerSend))
        guard !batch.isEmpty else { return false }
        let text = DiffAgentNoteFormatter.formatNotes(batch, maxNotes: Self.maxNotesPerSend)
        guard !text.isEmpty else { return false }

        let gen = generation
        lastError = nil
        let outcome: TerminalDeliveryResult
        do {
            outcome = try await repository.send(ids: batch.map(\.id)) {
                await sendToBoundTarget(text, boundTarget)
            }
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
            return true // Delivery succeeded, only persistence failed.
        }
        guard gen == generation else { return false }
        switch outcome {
        case .written:
            break
        case .rejected(.bracketedPasteRequired):
            lastError = "目标终端未开启括号粘贴模式，已阻止多行发送。"
            return false
        case .rejected(.wrongSession), .rejected(.staleGeneration), .rejected(.notAttached), .rejected(.closed):
            lastError = "会话已变化，未执行。"
            return false
        default:
            lastError = "终端未就绪，批注保持「待发送」状态。"
            return false
        }
        statusNotice = "已发送 \(batch.count) 条批注给 Agent。"
        return true
    }

    static func sortedForAgent(_ list: [DiffReviewComment]) -> [DiffReviewComment] {
        list.sorted { lhs, rhs in
            if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
            if lhs.startLine != rhs.startLine { return lhs.startLine < rhs.startLine }
            if lhs.endLine != rhs.endLine { return lhs.endLine < rhs.endLine }
            if lhs.createdAtUnixMs != rhs.createdAtUnixMs { return lhs.createdAtUnixMs < rhs.createdAtUnixMs }
            return lhs.id < rhs.id
        }
    }

    // MARK: - Virtualized Row Flattening

    static func anchor(for line: DiffLine) -> (side: DiffCommentSide, line: Int)? {
        switch line.kind {
        case .meta: return nil
        case .deletion: return line.oldLineNumber.map { (.old, $0) }
        case .addition, .context: return line.newLineNumber.map { (.new, $0) }
        }
    }

    private func splitRows(for file: DiffFileDocument) -> [SideBySideDiffRow] {
        if let cached = splitRowCache[file.id] { return cached }
        let built = SideBySideDiffBuilder.buildRows(for: file, includeHunkHeaders: true)
        splitRowCache[file.id] = built
        return built
    }

    var rows: [DiffReviewRow] {
        var out: [DiffReviewRow] = []
        out.reserveCapacity(document.files.reduce(document.files.count) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count + 1 } })
        let byAnchor = Dictionary(grouping: comments) {
            DiffCommentAnchor.key(filePath: $0.filePath, side: $0.side, line: $0.startLine)
        }
        let composerKey = activeComposer?.key

        for file in document.files {
            let folded = foldedPaths.contains(file.path)
            let headerID = "\(file.id)#hdr"
            out.append(DiffReviewRow(id: headerID, filePath: file.path, kind: .fileHeader(file, isFolded: folded)))
            if folded { continue }
            if file.isBinary {
                out.append(DiffReviewRow(id: "\(file.id)#bin", filePath: file.path, kind: .binaryCard(file)))
                continue
            }
            if isCollapsed(file) {
                out.append(DiffReviewRow(id: "\(file.id)#collapsed", filePath: file.path, kind: .collapsedBanner(file)))
                continue
            }
            var placed = Set<String>()
            func appendThread(side: DiffCommentSide, line: Int?) {
                guard let line else { return }
                let key = DiffCommentAnchor.key(filePath: file.path, side: side, line: line)
                for comment in byAnchor[key] ?? [] where placed.insert(comment.id).inserted {
                    out.append(DiffReviewRow(id: "\(file.id)#c:\(comment.id)", filePath: file.path, kind: .comment(comment)))
                }
                if key == composerKey, let anchor = activeComposer {
                    out.append(DiffReviewRow(id: "\(file.id)#composer:\(anchor.key):\(anchor.anchorText)", filePath: file.path, kind: .composer(anchor)))
                }
            }
            switch renderMode {
            case .unified:
                for hunk in file.hunks {
                    out.append(DiffReviewRow(id: "\(file.id)#\(hunk.id)", filePath: file.path, kind: .hunkHeader(hunk)))
                    for line in hunk.lines {
                        out.append(DiffReviewRow(
                            id: "\(file.id)#\(line.id)", filePath: file.path,
                            kind: .unifiedLine(line, language: file.language)
                        ))
                        if let anchor = Self.anchor(for: line) { appendThread(side: anchor.side, line: anchor.line) }
                        if line.kind == .context { appendThread(side: .old, line: line.oldLineNumber) }
                    }
                }
            case .sideBySide:
                for row in splitRows(for: file) {
                    out.append(DiffReviewRow(
                        id: "\(file.id)#\(row.id)", filePath: file.path,
                        kind: .splitLine(row, language: file.language)
                    ))
                    guard !row.isMeta else { continue }
                    appendThread(side: .old, line: row.left?.oldLineNumber)
                    appendThread(side: .new, line: row.right?.newLineNumber)
                }
            }
            for comment in comments where comment.filePath == file.path && !placed.contains(comment.id) {
                out.append(DiffReviewRow(id: "\(file.id)#c:\(comment.id)", filePath: file.path, kind: .comment(comment)))
            }
        }
        return out
    }
}
