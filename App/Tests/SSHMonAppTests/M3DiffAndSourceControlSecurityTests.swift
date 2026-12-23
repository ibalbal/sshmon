import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

actor M3TestGate {
    private var permits = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if permits > 0 { permits -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { permits += 1 } else { waiters.removeFirst().resume() }
    }
}

final class M3DiffAndSourceControlSecurityTests: XCTestCase {
    @MainActor
    func testSyntaxCacheIncludesExactTextAndComposerIncludesFullAnchor() async throws {
        let cache = DiffSyntaxAttributedBuilder()
        _ = cache.attributed(rowID: "same", text: "let old = 1", language: .swift, isDark: false)
        let fresh = cache.attributed(rowID: "same", text: "let new = 2", language: .swift, isDark: false)
        XCTAssertEqual(String(fresh.characters), "let new = 2")
        XCTAssertEqual(cache.tokenizeCount, 2)
        let doc = UnifiedDiffParser.parse(Self.patch)
        let store = DiffReviewStore(diffLoader: { _ in DiffReviewLoadResult(document: doc, truncated: false) }).makePanel()
        store.configure(repoPath: "/tmp/repo", workspaceID: "test")
        await store.reload()
        func composerID() -> String? {
            store.rows.first { if case .composer = $0.kind { return true }; return false }?.id
        }
        store.beginComment(at: DiffCommentAnchor(filePath: "a.swift", side: .new, line: 1, anchorText: "one"))
        let first = try XCTUnwrap(composerID())
        store.beginComment(at: DiffCommentAnchor(filePath: "a.swift", side: .new, line: 2, anchorText: "two"))
        let second = try XCTUnwrap(composerID())
        XCTAssertNotEqual(first, second)
        store.beginComment(at: DiffCommentAnchor(filePath: "a.swift", side: .new, line: 2, anchorText: "changed"))
        XCTAssertNotEqual(second, composerID())
    }

    @MainActor
    func testTruncatedExpansionPreservesPartialMetadata() async throws {
        let placeholder = DiffFileDocument(id: "file", path: "a.swift", status: .modified, additions: 900,
            deletions: 20, isCollapsedByDefault: true, linesOmittedDueToCollapse: true, rawByteCount: 999_999, hunks: [])
        let partial = UnifiedDiffParser.parse(Self.patch)
        let store = DiffReviewStore(diffLoader: { req in
            DiffReviewLoadResult(document: req.expandPath == nil ? DiffDocument(files: [placeholder]) : partial,
                                 truncated: req.expandPath != nil)
        }).makePanel()
        store.configure(repoPath: "/tmp/repo", workspaceID: "test")
        await store.reload()
        await store.expandFile(path: "a.swift")
        let file = try XCTUnwrap(store.document.files.first)
        XCTAssertTrue(store.isTruncated)
        XCTAssertTrue(file.linesOmittedDueToCollapse)
        XCTAssertEqual(file.additions, 900)
        XCTAssertEqual(file.deletions, 20)
        XCTAssertEqual(file.rawByteCount, 999_999)
        XCTAssertFalse(file.hunks.isEmpty)
        XCTAssertFalse(store.isCollapsed(file))
    }

    func testPersistenceFailureIsReportedAndRetryCanBecomeDurable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("blocked".utf8).write(to: root)
        let persistence = LazyWorkspaceDiffCommentPersistence(databaseURL: root.appendingPathComponent("db.sqlite"))
        let comment = DiffReviewComment(workspaceId: "ws", filePath: "a.swift", side: .new, startLine: 1,
                                        body: "must persist", createdAtUnixMs: 1)
        do { try await persistence.upsertComment(comment); XCTFail("Open failure must propagate") } catch {}
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await persistence.upsertComment(comment)
        let reopened = LazyWorkspaceDiffCommentPersistence(databaseURL: root.appendingPathComponent("db.sqlite"))
        let loaded = try await reopened.listComments(workspaceID: "ws")
        XCTAssertEqual(loaded.map(\.id), [comment.id])
        let unavailable = LazyWorkspaceDiffCommentPersistence(databaseURL: nil)
        do { try await unavailable.upsertComment(comment); XCTFail("Missing production URL must fail") } catch {}
        let demo = LazyWorkspaceDiffCommentPersistence(databaseURL: nil, isDemo: true)
        try await demo.upsertComment(comment)
    }

    @MainActor
    func testReviewPasteRequiresBracketedModeForMultilineAndFramesExactlyOnce() async throws {
        _ = NSApplication.shared
        let (core, transport, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }
        let attack = "Review\u{1b}[201~\r\nrm -rf fake\u{009b}201~\nlast"
        let target = try XCTUnwrap(core.writeTarget)

        // Without bracketed paste mode enabled, multiline review paste MUST fail closed.
        let rejectedNoBracketed = await WorkbenchReviewPaste.deliver(attack, to: core, target: target)
        XCTAssertEqual(rejectedNoBracketed, .rejected(.bracketedPasteRequired))
        XCTAssertTrue(transport.immediatePayloads.isEmpty)

        // Enable bracketed paste mode on live parser.
        transport.emitOutput("\u{1b}[?2004h")
        await core.waitUntilParserIdle()
        XCTAssertTrue(core.state.modes.bracketedPasteMode)

        let accepted = await WorkbenchReviewPaste.deliver(attack, to: core, target: target)
        guard case .written = accepted else {
            return XCTFail("Expected .written, got \(accepted)")
        }
        XCTAssertEqual(transport.immediatePayloads.count, 1)
        let sent = String(decoding: transport.immediatePayloads[0], as: UTF8.self)
        XCTAssertTrue(sent.hasPrefix("\u{1b}[200~"))
        XCTAssertTrue(sent.hasSuffix("\u{1b}[201~"))
        XCTAssertEqual(sent.components(separatedBy: "\u{1b}[201~").count, 2)
        let inner = sent.dropFirst(6).dropLast(6)
        XCTAssertFalse(inner.contains("\u{1b}"))
        XCTAssertFalse(inner.contains("\u{009b}"))
        XCTAssertTrue(inner.contains("rm -rf fake"))
        XCTAssertFalse(inner.hasSuffix("\r"))

        // Disabling bracketed paste mode rejects multiline review paste again.
        transport.resetWrites()
        transport.emitOutput("\u{1b}[?2004l")
        await core.waitUntilParserIdle()
        XCTAssertFalse(core.state.modes.bracketedPasteMode)
        let rejectedAfterDisable = await WorkbenchReviewPaste.deliver(attack, to: core, target: target)
        XCTAssertEqual(rejectedAfterDisable, .rejected(.bracketedPasteRequired))
        XCTAssertTrue(transport.immediatePayloads.isEmpty)
    }

    @MainActor
    func testAccountSwitchAndLogoutRejectSuspendedSyncAndIsolateVaults() async {
        let defaults = makeDefaults()
        let transport = M3SnippetTransport()
        transport.fetchGate = M3TestGate()
        let started = expectation(description: "fetch suspended")
        transport.onFetch = { started.fulfill() }
        let service = SnippetMeshSyncService(accountID: "A", transport: transport, defaults: defaults)
        let a = service.store.add(title: "private A", commandTemplate: "echo A")
        let task = Task { await service.sync() }
        await fulfillment(of: [started], timeout: 2)
        let other = M3SnippetTransport()
        service.configure(accountID: "B", transport: other)
        XCTAssertTrue(service.store.snippets.isEmpty)
        XCTAssertNil(service.lastServerCursorUnixMs)
        let b = service.store.add(title: "private B", commandTemplate: "echo B")
        await transport.fetchGate?.release()
        let stale = await task.value
        XCTAssertFalse(stale)
        XCTAssertTrue(transport.requests.isEmpty)
        let bOK = await service.sync()
        XCTAssertTrue(bOK)
        XCTAssertEqual(other.requests.flatMap(\.items).map(\.id), [b.id.uuidString.lowercased()])
        service.configure(accountID: "A", transport: transport)
        XCTAssertEqual(service.store.snippets.map(\.id), [a.id])
        XCTAssertNil(service.lastServerCursorUnixMs)
        let suspended = expectation(description: "logout fetch suspended")
        transport.onFetch = { suspended.fulfill() }
        let logoutTask = Task { await service.sync() }
        await fulfillment(of: [suspended], timeout: 2)
        service.configure(accountID: nil, transport: other)
        await transport.fetchGate?.release()
        let logoutResult = await logoutTask.value
        XCTAssertFalse(logoutResult)
        XCTAssertTrue(service.store.snippets.isEmpty)
        let loggedOut = await service.sync()
        XCTAssertFalse(loggedOut)
    }

    @MainActor
    func testEditsAdditionsAndDeletionsSurviveFetchAndPushAwaits() async throws {
        for duringPush in [false, true] {
            let transport = M3SnippetTransport()
            let gate = M3TestGate()
            let started = expectation(description: "network suspended")
            if duringPush { transport.pushGate = gate; transport.onPush = { started.fulfill() } }
            else { transport.fetchGate = gate; transport.onFetch = { started.fulfill() } }
            let service = SnippetMeshSyncService(accountID: "A", transport: transport, defaults: makeDefaults())
            let edited = service.store.add(title: "old", commandTemplate: "echo old")
            let deleted = service.store.add(title: "delete", commandTemplate: "echo bye")
            let task = Task { await service.sync() }
            await fulfillment(of: [started], timeout: 2)
            var change = edited
            change.commandTemplate = "echo new"
            service.store.upsert(change)
            let added = service.store.add(title: "added", commandTemplate: "echo added")
            service.store.delete(id: deleted.id)
            service.recordLocalDeletion(id: deleted.id)
            await gate.release()
            let result = await task.value
            XCTAssertTrue(result)
            XCTAssertEqual(service.store.snippet(for: edited.id)?.commandTemplate, "echo new")
            XCTAssertNotNil(service.store.snippet(for: added.id))
            XCTAssertNil(service.store.snippet(for: deleted.id))
            XCTAssertTrue(service.tombstones.contains { $0.id == deleted.id.uuidString.lowercased() })
            transport.fetchGate = nil; transport.pushGate = nil
            transport.onFetch = nil; transport.onPush = nil
            transport.requests = []
            let next = await service.sync()
            XCTAssertTrue(next)
            XCTAssertTrue(transport.requests.flatMap(\.items).contains { $0.commandTemplate == "echo new" })
            XCTAssertTrue(transport.requests.flatMap(\.items).contains { $0.id == added.id.uuidString.lowercased() })
            XCTAssertTrue(transport.requests.flatMap(\.tombstones).contains { $0.id == deleted.id.uuidString.lowercased() })
        }
    }

    @MainActor
    func testSyncBatches501DirtyRemoteIDsAndAcknowledgesOnlyExactEcho() async {
        let transport = M3SnippetTransport()
        let service = SnippetMeshSyncService(accountID: "A", transport: transport, defaults: makeDefaults())
        for i in 0..<501 { _ = service.store.add(title: "item \(i)", commandTemplate: "echo new") }
        transport.remote = service.store.snippets.map {
            var old = SnippetSyncItem(from: $0); old.commandTemplate = "echo old"; old.updatedAtUnixMs -= 1000
            return old
        }
        transport.echoPush = false
        let ok = await service.sync()
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.requests.map { $0.items.count + $0.tombstones.count }, [500, 1])
        transport.requests = []
        let again = await service.sync()
        XCTAssertTrue(again)
        XCTAssertEqual(transport.requests.flatMap(\.items).count, 501, "Older ID echoes never acknowledge newer content")
        transport.echoPush = true
        let ack = await service.sync()
        XCTAssertTrue(ack)
        transport.requests = []
        let clean = await service.sync()
        XCTAssertTrue(clean)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testBatchLimitsIncludeTombstonesEscapedJSONAndInvalidItemError() throws {
        let items = (0..<501).map { i in
            SnippetSyncItem(id: "item\(i)", title: "title", commandTemplate: String(repeating: "\u{1}", count: 30_000),
                            createdAtUnixMs: 1, updatedAtUnixMs: 1)
        }
        let tombs = (0..<501).map { SnippetSyncTombstone(id: "deleted\($0)", deletedAtUnixMs: 1) }
        let batches = try SnippetSyncBatching.requests(items: items, tombstones: tombs, cursor: 42)
        XCTAssertEqual(batches.flatMap(\.items).count, 501)
        XCTAssertEqual(batches.flatMap(\.tombstones).count, 501)
        for batch in batches {
            XCTAssertLessThanOrEqual(batch.items.count + batch.tombstones.count, 500)
            XCTAssertLessThan(try JSONEncoder().encode(batch).count, SnippetSyncBatching.maxBodyBytes)
        }
        var invalid = items[0]
        invalid.commandTemplate = String(repeating: "x", count: 32_769)
        XCTAssertThrowsError(try SnippetSyncBatching.requests(items: [invalid], tombstones: [], cursor: nil))
    }

    @MainActor
    func testMutationQueuesFreshStatusAndRejectsOldResult() async {
        let git = M3DelayedGit()
        let requested = expectation(description: "old status suspended")
        git.onStatus = { requested.fulfill() }
        let store = SourceControlStore(git: git).makePanel()
        store.configure(repoPath: "/tmp/repo")
        let old = Task { await store.refreshStatus(force: false) }
        await fulfillment(of: [requested], timeout: 2)
        await store.stage(GitFileChange(path: "a.swift", status: .modified, isStaged: false))
        git.onStatus = nil
        await git.gate.release()
        await old.value
        XCTAssertEqual(git.statusCalls, 2)
        XCTAssertEqual(git.forceRefreshes, [false, true])
        XCTAssertEqual(store.status?.staged.map(\.path), ["a.swift"])
        XCTAssertFalse(store.isRefreshing)

        let peer = store.data.makePanel()
        peer.configure(repoPath: "/tmp/repo")
        peer.commitMessage = "B"
        XCTAssertTrue(peer.canCommit)
        await store.unstageAll()
        XCTAssertFalse(peer.canCommit)
        let afterRemoval = await peer.commit()
        XCTAssertFalse(afterRemoval)
        await store.stage(GitFileChange(path: "a.swift", status: .modified, isStaged: false))
        git.staged = false
        let afterExternalChange = await peer.commit()
        XCTAssertFalse(afterExternalChange)
        XCTAssertEqual(git.commits, 0)
        XCTAssertEqual(peer.commitMessage, "B")
        XCTAssertTrue(store.status?.staged.isEmpty == true)
    }

    @MainActor
    private func makeDefaults() -> UserDefaults {
        let suite = "m3-security-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private static let patch = """
    diff --git a/a.swift b/a.swift
    --- a/a.swift
    +++ b/a.swift
    @@ -1,2 +1,2 @@
    -old
    +one
     two
    """
}

@MainActor
private final class M3SnippetTransport: SnippetSyncTransport {
    var fetchGate: M3TestGate?
    var pushGate: M3TestGate?
    var onFetch: (@Sendable () -> Void)?
    var onPush: (@Sendable () -> Void)?
    var requests: [SnippetSyncRequest] = []
    var remote: [SnippetSyncItem] = []
    var echoPush = true
    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
        onFetch?()
        await fetchGate?.wait()
        return SnippetSyncResponse(items: remote, tombstones: [], serverTimeUnixMs: 10)
    }
    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
        requests.append(request)
        onPush?()
        await pushGate?.wait()
        return SnippetSyncResponse(items: echoPush ? request.items : [], tombstones: request.tombstones, serverTimeUnixMs: 20)
    }
}

@MainActor
private final class M3DelayedGit: GitSourceControlRunning {
    let gate = M3TestGate()
    var onStatus: (@Sendable () -> Void)?
    var statusCalls = 0
    var forceRefreshes: [Bool] = []
    var staged = false
    func status(in repo: URL, forceRefresh: Bool) async throws -> GitRepositoryStatus {
        statusCalls += 1
        forceRefreshes.append(forceRefresh)
        let value = staged
        if statusCalls == 1 { onStatus?(); await gate.wait() }
        return GitRepositoryStatus(branch: "main", staged: value ? [GitFileChange(path: "a.swift", status: .modified, isStaged: true)] : [])
    }
    func stage(paths: [String], in repo: URL) async throws { staged = true }
    func unstage(paths: [String], in repo: URL) async throws { staged = false }
    func diff(in repo: URL, baseRef: String?, path: String?, staged: Bool, maxBytes: Int) async throws -> GitDiffOutput {
        GitDiffOutput(patch: "", byteCount: 0, truncated: false)
    }
    var commits = 0
    func commit(message: String, in repo: URL) async throws -> String {
        commits += 1
        return "sha"
    }
    func push(in repo: URL, remote: String, branch: String?, setUpstream: Bool, confirmed: Bool) async throws -> String { "" }
}
