import Foundation
import Observation
import SSHMonCore

/// Pure `@Observable` coordinator for the native virtualized Diff review drawer:
/// loads `DiffDocument`s through an injectable loader, pre-flattens virtualized rows for
/// unified / side-by-side modes, lazily expands collapsed large files, persists line-level
/// comments, and injects sanitized open notes into the active terminal.
@MainActor
@Observable
final class DiffReviewStore {
    static let maxNotesPerSend = 50
    static let maxAnchorTextScalars = 400

    var renderMode: DiffRenderMode = .unified {
        didSet { if oldValue != renderMode { rebuildRows() } }
    }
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
    private(set) var comments: [DiffReviewComment] = []
    var selectedCommentIDs: Set<String> = []
    private(set) var activeComposer: DiffCommentAnchor?
    private(set) var rows: [DiffReviewRow] = []
    private(set) var fileHeaderRowIDs: [String: String] = [:]
    private(set) var isSendingNotes = false
    var lastError: String?
    var statusNotice: String?

    /// Captures the active terminal's `TerminalWriteTarget` so callers can bind a target synchronously
    /// at click time before any async `Task` or focus change (`P2-0506-confirm-target`).
    @ObservationIgnored var captureActiveWriteTarget: (@MainActor () -> TerminalWriteTarget?)?
    /// Delivers text strictly to a previously captured `TerminalWriteTarget`.
    @ObservationIgnored var sendToBoundTarget: (@MainActor (String, TerminalWriteTarget) async -> TerminalDeliveryResult)?
    @ObservationIgnored let authorName: String
    @ObservationIgnored private let diffLoader: DiffDocumentLoader
    @ObservationIgnored private let persistence: any DiffCommentPersisting
    @ObservationIgnored private let nowUnixMs: @Sendable () -> Int64
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var splitRowCache: [String: [SideBySideDiffRow]] = [:]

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

    // MARK: - Derived State

    var openComments: [DiffReviewComment] { comments.filter { $0.status == .open } }

    /// Open comments currently selected for the batch `发送 N 条批注给 Agent` action.
    var selectedOpenComments: [DiffReviewComment] {
        openComments.filter { selectedCommentIDs.contains($0.id) }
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
        comments = []
        selectedCommentIDs = []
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
        rebuildRows()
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
            let result = try await diffLoader(DiffReviewLoadRequest(repoPath: repoPath, scope: scope, expandPath: nil))
            guard gen == generation else { return }
            document = result.document
            isTruncated = result.truncated
            expandedPaths = []
            expandingPaths = []
            splitRowCache = [:]
            hasLoaded = true
            await reloadComments(generation: gen)
            guard gen == generation else { return }
            rebuildRows()
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            lastError = SourceControlErrorFormatter.message(for: error)
            hasLoaded = true
            rebuildRows()
        }
    }

    private func reloadComments(generation gen: UInt64) async {
        guard let workspaceID else { return }
        do {
            let loaded = try await persistence.listComments(workspaceID: workspaceID)
            guard gen == generation else { return }
            let previouslyKnown = Set(comments.map(\.id))
            comments = loaded
            for comment in loaded where comment.status == .open && !previouslyKnown.contains(comment.id) {
                selectedCommentIDs.insert(comment.id)
            }
        } catch {
            guard gen == generation else { return }
            lastError = SourceControlErrorFormatter.message(for: error)
        }
    }

    /// Lazily expands a collapsed large file, fetching its full patch only when lines were omitted.
    func expandFile(path: String) async {
        guard let repoPath, let file = document.files.first(where: { $0.path == path }), !file.isBinary else { return }
        if !file.hunks.isEmpty {
            expandedPaths.insert(path)
            rebuildRows()
            return
        }
        guard !expandingPaths.contains(path) else { return }
        let gen = generation
        expandingPaths.insert(path)
        defer { if gen == generation { expandingPaths.remove(path) } }
        do {
            let result = try await diffLoader(DiffReviewLoadRequest(repoPath: repoPath, scope: scope, expandPath: path))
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
            rebuildRows()
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            lastError = SourceControlErrorFormatter.message(for: error)
        }
    }

    func toggleFold(path: String) {
        if foldedPaths.contains(path) { foldedPaths.remove(path) } else { foldedPaths.insert(path) }
        rebuildRows()
    }

    // MARK: - Comments

    func beginComment(at anchor: DiffCommentAnchor) {
        activeComposer = anchor
        rebuildRows()
    }

    func cancelComposer() {
        guard activeComposer != nil else { return }
        activeComposer = nil
        rebuildRows()
    }

    @discardableResult
    func submitComment(body rawBody: String) async -> Bool {
        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let anchor = activeComposer, let workspaceID else { return false }
        let gen = generation
        let comment = DiffReviewComment(
            workspaceId: workspaceID,
            filePath: anchor.filePath,
            side: anchor.side,
            startLine: anchor.line,
            anchorText: String(String.UnicodeScalarView(anchor.anchorText.unicodeScalars.prefix(Self.maxAnchorTextScalars))),
            body: body,
            createdAtUnixMs: nowUnixMs()
        )
        do {
            try await persistence.upsertComment(comment)
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
            return false
        }
        guard gen == generation else { return false }
        comments.append(comment)
        selectedCommentIDs.insert(comment.id)
        if activeComposer == anchor { activeComposer = nil }
        rebuildRows()
        return true
    }

    @discardableResult
    func reply(to commentID: String, body rawBody: String, resolve: Bool = false) async -> Bool {
        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, comments.contains(where: { $0.id == commentID }) else { return false }
        let gen = generation
        let reply = DiffReviewReply(author: authorName, body: body, createdAtUnixMs: nowUnixMs())
        do {
            let updated = try await persistence.appendReply(commentID: commentID, reply: reply, resolve: resolve)
            guard gen == generation, let index = comments.firstIndex(where: { $0.id == commentID }) else { return false }
            if let updated {
                comments[index] = updated
            } else {
                comments[index].replies.append(reply)
                if resolve { comments[index].status = .resolved }
            }
            rebuildRows()
            return true
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
            return false
        }
    }

    func setStatus(_ status: DiffCommentStatus, for commentID: String) async {
        guard let index = comments.firstIndex(where: { $0.id == commentID }), comments[index].status != status else { return }
        let gen = generation
        do {
            try await persistence.updateStatus(ids: [commentID], status: status)
            guard gen == generation, let idx = comments.firstIndex(where: { $0.id == commentID }) else { return }
            comments[idx].status = status
            comments[idx].updatedAtUnixMs = nowUnixMs()
            if status == .open { selectedCommentIDs.insert(commentID) }
            rebuildRows()
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
        }
    }

    func deleteComment(id commentID: String) async {
        let gen = generation
        do {
            try await persistence.deleteComment(id: commentID)
            guard gen == generation else { return }
            comments.removeAll { $0.id == commentID }
            selectedCommentIDs.remove(commentID)
            rebuildRows()
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
        }
    }

    func toggleSelection(_ commentID: String) {
        if selectedCommentIDs.contains(commentID) { selectedCommentIDs.remove(commentID) } else { selectedCommentIDs.insert(commentID) }
    }

    /// Packs selected open comments via `DiffAgentNoteFormatter` (ANSI / bracketed-paste safe) and
    /// injects them strictly into the caller-captured `boundTarget`. Comments flip to `.sentToAgent`
    /// strictly on confirmed delivery.
    @discardableResult
    func sendOpenNotesToAgent(boundTarget: TerminalWriteTarget) async -> Bool {
        guard !isSendingNotes else { return false }
        guard let sendToBoundTarget else {
            lastError = "没有可投递的终端。"
            return false
        }
        let batch = Array(Self.sortedForAgent(selectedOpenComments).prefix(Self.maxNotesPerSend))
        guard !batch.isEmpty else { return false }
        let text = DiffAgentNoteFormatter.formatNotes(batch, maxNotes: Self.maxNotesPerSend)
        guard !text.isEmpty else { return false }

        isSendingNotes = true
        defer { isSendingNotes = false }
        lastError = nil
        let outcome = await sendToBoundTarget(text, boundTarget)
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
        let ids = batch.map(\.id)
        let idSet = Set(ids)
        let stamp = nowUnixMs()
        for index in comments.indices where idSet.contains(comments[index].id) && comments[index].status == .open {
            comments[index].status = .sentToAgent
            comments[index].updatedAtUnixMs = stamp
        }
        selectedCommentIDs.subtract(idSet)
        statusNotice = "已发送 \(ids.count) 条批注给 Agent。"
        rebuildRows()
        do {
            try await persistence.updateStatus(ids: ids, status: .sentToAgent)
        } catch {
            lastError = SourceControlErrorFormatter.message(for: error)
        }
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

    func rebuildRows() {
        var out: [DiffReviewRow] = []
        out.reserveCapacity(document.files.reduce(document.files.count) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count + 1 } })
        var headers: [String: String] = [:]
        let byAnchor = Dictionary(grouping: comments) {
            DiffCommentAnchor.key(filePath: $0.filePath, side: $0.side, line: $0.startLine)
        }
        let composerKey = activeComposer?.key

        for file in document.files {
            let folded = foldedPaths.contains(file.path)
            let headerID = "\(file.id)#hdr"
            headers[file.path] = headerID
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
        rows = out
        fileHeaderRowIDs = headers
    }
}
