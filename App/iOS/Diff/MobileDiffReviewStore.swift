import CoreGraphics
import Foundation
import Observation
import SSHMonCore
import SSHMonPersistence

/// Persistence backend for inline diff review comments.
enum MobileDiffCommentBackend: Sendable {
    /// Demo mode / previews: comments live only in memory.
    case memory
    /// Owner-only (`0o600`) atomic JSON file fallback.
    case jsonFile(URL)
    /// Shared SQLite `WorkspaceStore` (`diff_comments`, schema v2).
    case workspace(WorkspaceStore)

    /// Per-workspace JSON fallback inside Application Support (`DiffReviews/<sha>.json`).
    static func jsonFile(workspaceID: String, directory: URL?) -> MobileDiffCommentBackend {
        guard let dir = directory?.appendingPathComponent("DiffReviews", isDirectory: true) else { return .memory }
        return .jsonFile(dir.appendingPathComponent("\(MobileSecureJSONFile.stableFileStem(workspaceID)).json"))
    }
}

/// Native virtualized diff review state shared by iPhone sheets and the iPad `.diffAndTerminal` split pane.
/// Parses unified `git diff` text via `SSHMonCore.UnifiedDiffParser`, keeps line-anchored review comments,
/// and injects sanitized open notes into the active terminal.
@MainActor
@Observable
final class MobileDiffReviewStore {
    /// Result of target-locked agent delivery, distinguishing stale/changed session targets
    /// (`"会话已变化，未执行"`) from general disconnect/failure while preserving open notes.
    enum AgentDeliveryResult: Equatable, Sendable {
        case written
        case targetChanged
        case failed
    }

    /// Delivers already-sanitized notes to the active terminal; returns `true` only when bytes were written.
    typealias AgentDelivery = @MainActor (String) async -> Bool

    enum DeliveryOutcome: Equatable {
        case idle
        case sent(Int)
        case noOpenNotes
        case noTerminal
        case targetChanged
        case failed
    }

    static let maxNotesPerBatch = 50
    static let localAuthor = "me"
    static let wideLayoutMinWidth: CGFloat = 700

    private(set) var document: DiffDocument = .empty
    private(set) var comments: [DiffReviewComment] = [] {
        didSet { rebuildLineIndex() }
    }
    var renderMode: DiffRenderMode
    var selectedFileID: String?
    private(set) var expandedFileIDs: Set<String> = []
    private(set) var lastDeliveryOutcome: DeliveryOutcome = .idle
    private(set) var persistenceError: String?
    private(set) var isDelivering = false
    @ObservationIgnored var mutatedCommentIDs: Set<String> = []
    @ObservationIgnored var didLoadComments = false
    @ObservationIgnored var commentLoadTask: Task<[DiffReviewComment], Never>?
    let workspaceID: String

    @ObservationIgnored let backend: MobileDiffCommentBackend
    @ObservationIgnored private let policy: LargeDiffCollapsePolicy
    @ObservationIgnored var deliverToAgent: AgentDelivery?
    @ObservationIgnored var persistTail: Task<Void, Never>?
    @ObservationIgnored private var lineIndex: [String: Int] = [:]
    @ObservationIgnored private var sideBySideCache: [String: [SideBySideDiffRow]] = [:]
    @ObservationIgnored private var loadedPatchFingerprint: Int?
    @ObservationIgnored private var rawPatch = ""
    @ObservationIgnored private var parseGeneration = 0

    init(
        workspaceID: String,
        backend: MobileDiffCommentBackend = .memory,
        policy: LargeDiffCollapsePolicy = .default,
        renderMode: DiffRenderMode = .unified,
        deliverToAgent: AgentDelivery? = nil
    ) {
        let trimmed = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.workspaceID = trimmed.isEmpty ? "default" : trimmed
        self.backend = backend
        self.policy = policy
        self.renderMode = renderMode
        self.deliverToAgent = deliverToAgent
    }

    /// iPad (regular width, wide pane) defaults to side-by-side; iPhone / compact panes default to unified.
    static func preferredRenderMode(isRegularWidth: Bool, availableWidth: CGFloat) -> DiffRenderMode {
        isRegularWidth && availableWidth >= wideLayoutMinWidth ? .sideBySide : .unified
    }

    // MARK: - Diff Document

    /// Parses `patch`; repeated loads of identical text are ignored so view refreshes stay cheap.
    nonisolated static let maxPatchBytes = 4 * 1024 * 1024

    @discardableResult
    func load(patch: String) async -> Bool {
        guard patch.utf8.count <= Self.maxPatchBytes else { return false }
        var hasher = Hasher()
        hasher.combine(patch)
        let fingerprint = hasher.finalize()
        if fingerprint == loadedPatchFingerprint { return !document.isEmpty }
        parseGeneration += 1
        let generation = parseGeneration
        let policy = self.policy
        let parsed = await Task.detached(priority: .userInitiated) {
            UnifiedDiffParser.parse(patch, policy: policy, parseCollapsedLines: false)
        }.value
        guard !Task.isCancelled, generation == parseGeneration else { return false }
        loadedPatchFingerprint = fingerprint
        rawPatch = patch
        document = parsed
        sideBySideCache.removeAll()
        expandedFileIDs.removeAll()
        if let selected = selectedFileID, !document.files.contains(where: { $0.id == selected }) {
            selectedFileID = nil
        }
        return !parsed.isEmpty
    }

    var visibleFiles: [DiffFileDocument] {
        guard let selectedFileID else { return document.files }
        return document.files.filter { $0.id == selectedFileID }
    }

    func isCollapsed(_ file: DiffFileDocument) -> Bool {
        let large = file.isCollapsedByDefault || policy.shouldCollapse(
            lineCount: file.totalChangedLines,
            rawByteCount: file.rawByteCount,
            isBinary: file.isBinary
        )
        return large && !expandedFileIDs.contains(file.id)
    }

    func toggleExpanded(_ fileID: String) async {
        if expandedFileIDs.contains(fileID) {
            expandedFileIDs.remove(fileID)
            return
        }
        guard let file = document.files.first(where: { $0.id == fileID }) else { return }
        if file.linesOmittedDueToCollapse {
            let patch = rawPatch
            let generation = parseGeneration
            // Retain only this file's lines; every other file still uses fast-skip parsing.
            let expanded = await Task.detached(priority: .userInitiated) {
                MobileDiffLazyParser.expand(fileID: fileID, in: patch)
            }.value
            guard !Task.isCancelled, generation == parseGeneration, let expanded else { return }
            document = DiffDocument(files: document.files.map { $0.id == fileID ? expanded : $0 })
            sideBySideCache[fileID] = nil
        }
        expandedFileIDs.insert(fileID)
    }

    func sideBySideRows(for file: DiffFileDocument) -> [SideBySideDiffRow] {
        if let cached = sideBySideCache[file.id] { return cached }
        let rows = SideBySideDiffBuilder.buildRows(for: file)
        sideBySideCache[file.id] = rows
        return rows
    }

    // MARK: - Comments

    var canEditComments: Bool {
        if case .memory = backend { return true }
        return didLoadComments
    }

    var openComments: [DiffReviewComment] { comments.filter { $0.status == .open } }
    var openCount: Int { comments.reduce(0) { $0 + ($1.status == .open ? 1 : 0) } }

    func comment(id: String) -> DiffReviewComment? { comments.first { $0.id == id } }

    func commentCount(path: String, side: DiffCommentSide, line: Int) -> Int {
        lineIndex[Self.lineKey(path, side, line)] ?? 0
    }

    func comments(path: String, side: DiffCommentSide, line: Int) -> [DiffReviewComment] {
        guard commentCount(path: path, side: side, line: line) > 0 else { return [] }
        return comments.filter { $0.filePath == path && $0.side == side && $0.startLine == line }
    }

    @discardableResult
    func addComment(
        filePath: String,
        side: DiffCommentSide,
        line: Int,
        endLine: Int? = nil,
        anchorText: String = "",
        body: String
    ) -> DiffReviewComment? {
        guard canEditComments else { return nil }
        let cleanBody = Self.clamp(body.trimmingCharacters(in: .whitespacesAndNewlines), scalars: 8_000)
        guard !cleanBody.isEmpty, !filePath.isEmpty else { return nil }
        let comment = DiffReviewComment(
            workspaceId: workspaceID,
            filePath: filePath,
            side: side,
            startLine: line,
            endLine: endLine,
            anchorText: Self.clamp(anchorText, scalars: 512),
            body: cleanBody
        )
        guard acceptsSnapshot(comments + [comment]) else { return nil }
        mutatedCommentIDs.insert(comment.id)
        comments.append(comment)
        persist(comment)
        return comment
    }

    @discardableResult
    func reply(to id: String, body: String, author: String = localAuthor, resolve: Bool = false) -> Bool {
        guard canEditComments else { return false }
        let cleanBody = Self.clamp(body.trimmingCharacters(in: .whitespacesAndNewlines), scalars: 8_000)
        guard let idx = comments.firstIndex(where: { $0.id == id }), !cleanBody.isEmpty || resolve else { return false }
        var updated = comments[idx]
        if !cleanBody.isEmpty {
            guard updated.replies.count < WorkspaceStore.maxRepliesPerDiffComment else { return false }
            updated.replies.append(DiffReviewReply(author: Self.clamp(author, scalars: 128), body: cleanBody))
        }
        if resolve { updated.status = .resolved }
        updated.updatedAtUnixMs = Self.nowUnixMs()
        var candidate = comments
        candidate[idx] = updated
        guard acceptsSnapshot(candidate) else { return false }
        mutatedCommentIDs.insert(id)
        comments = candidate
        persist(updated)
        return true
    }

    func setStatus(_ status: DiffCommentStatus, for id: String) {
        guard canEditComments else { return }
        guard let idx = comments.firstIndex(where: { $0.id == id }), comments[idx].status != status else { return }
        var candidate = comments
        candidate[idx].status = status
        candidate[idx].updatedAtUnixMs = Self.nowUnixMs()
        guard acceptsSnapshot(candidate) else { return }
        mutatedCommentIDs.insert(id)
        comments = candidate
        persist(comments[idx])
    }

    func resolve(id: String) { setStatus(.resolved, for: id) }
    func reopen(id: String) { setStatus(.open, for: id) }

    func delete(id: String) {
        guard canEditComments else { return }
        guard comments.contains(where: { $0.id == id }) else { return }
        mutatedCommentIDs.insert(id)
        comments.removeAll { $0.id == id }
        persistDeletion(id: id)
    }

    // MARK: - Agent Injection

    /// Packs up to `maxNotesPerBatch` open notes through `DiffAgentNoteFormatter` (ANSI / `ESC[201~` stripped)
    /// and writes them into the active terminal via `deliverToAgent`.
    @discardableResult
    func sendOpenNotesToAgent() async -> Int {
        guard let deliverToAgent else {
            guard !isDelivering, canEditComments else { return 0 }
            let batch = Array(openComments.sorted(by: Self.noteOrder).prefix(Self.maxNotesPerBatch))
            lastDeliveryOutcome = batch.isEmpty ? .noOpenNotes : .noTerminal
            return 0
        }
        return await sendOpenNotesToAgent { text in
            await deliverToAgent(text) ? .written : .failed
        }
    }

    /// Target-locked batch delivery accepting a pre-captured delivery closure whose `TerminalWriteTarget`
    /// was snapshotted synchronously at user tap time (06C-C #1, P2-0506-confirm-target).
    /// Notes flip to `.sentToAgent` strictly when delivery returns `.written`.
    @discardableResult
    func sendOpenNotesToAgent(
        using deliver: @escaping @MainActor (String) async -> AgentDeliveryResult
    ) async -> Int {
        guard !isDelivering, canEditComments else { return 0 }
        isDelivering = true
        defer { isDelivering = false }
        let batch = Array(openComments.sorted(by: Self.noteOrder).prefix(Self.maxNotesPerBatch))
        guard !batch.isEmpty else {
            lastDeliveryOutcome = .noOpenNotes
            return 0
        }
        let batchIDs = Set(batch.map(\.id))
        let staged = comments.map { comment -> DiffReviewComment in
            var next = comment
            if batchIDs.contains(next.id) { next.status = .sentToAgent; next.updatedAtUnixMs = Self.nowUnixMs() }
            return next
        }
        guard acceptsSnapshot(staged) else { lastDeliveryOutcome = .failed; return 0 }
        let text = DiffAgentNoteFormatter.formatNotes(batch, maxNotes: Self.maxNotesPerBatch)
        guard !text.isEmpty else {
            lastDeliveryOutcome = .failed
            return 0
        }
        switch await deliver(text) {
        case .written:
            break
        case .targetChanged:
            lastDeliveryOutcome = .targetChanged
            return 0
        case .failed:
            lastDeliveryOutcome = .failed
            return 0
        }
        // Edits/deletions made during the write remain open and are never overwritten.
        let unchanged = batch.filter { comment(id: $0.id) == $0 }
        let ids = Set(unchanged.map(\.id))
        let now = Self.nowUnixMs()
        var changed: [DiffReviewComment] = []
        var next = comments
        for idx in next.indices where ids.contains(next[idx].id) {
            next[idx].status = .sentToAgent
            next[idx].updatedAtUnixMs = now
            changed.append(next[idx])
        }
        guard acceptsSnapshot(next) else { return 0 }
        mutatedCommentIDs.formUnion(ids)
        comments = next
        changed.forEach(persist)
        lastDeliveryOutcome = .sent(changed.count)
        return changed.count
    }

    func recordDeliveryOutcome(_ outcome: DeliveryOutcome) { lastDeliveryOutcome = outcome }

    func clearDeliveryOutcome() { lastDeliveryOutcome = .idle }

    // MARK: - Internals

    func replaceAllComments(_ loaded: [DiffReviewComment]) {
        let incoming = loaded.filter { $0.workspaceId == workspaceID && !mutatedCommentIDs.contains($0.id) }
        comments = incoming + comments.filter { mutatedCommentIDs.contains($0.id) }
    }

    func recordPersistenceError(_ message: String?) { persistenceError = message }

    private func rebuildLineIndex() {
        var index: [String: Int] = [:]
        for comment in comments {
            index[Self.lineKey(comment.filePath, comment.side, comment.startLine), default: 0] += 1
        }
        lineIndex = index
    }

    private static func lineKey(_ path: String, _ side: DiffCommentSide, _ line: Int) -> String {
        "\(side.rawValue)|\(line)|\(path)"
    }

    private static func noteOrder(_ lhs: DiffReviewComment, _ rhs: DiffReviewComment) -> Bool {
        if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
        if lhs.startLine != rhs.startLine { return lhs.startLine < rhs.startLine }
        if lhs.createdAtUnixMs != rhs.createdAtUnixMs { return lhs.createdAtUnixMs < rhs.createdAtUnixMs }
        return lhs.id < rhs.id
    }

    static func clamp(_ raw: String, scalars limit: Int) -> String {
        guard raw.unicodeScalars.count > limit else { return raw }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: raw.unicodeScalars.prefix(limit))
        return String(view)
    }

    static func nowUnixMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
}
