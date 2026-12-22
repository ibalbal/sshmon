import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonPersistence
@testable import SSHMonSSHMac

final class M3DiffAndSourceControlAppTests: XCTestCase {
    private static let samplePatch = """
    diff --git a/Sources/App.swift b/Sources/App.swift
    index 1111111..2222222 100644
    --- a/Sources/App.swift
    +++ b/Sources/App.swift
    @@ -1,3 +1,4 @@
     let keep = 1
    -let oldVal = 2
    +let newVal = 3
    +let added = 4
    """

    // MARK: - 1. DiffReviewStore: Unified/Split, Large Collapse Expand, SQLite Round-Trip, Sanitized Delivery

    @MainActor
    func testDiffReviewStoreSwitchModesAndExpandCollapsedLargeFile() async {
        let collapsedFile = DiffFileDocument(
            id: "0:Big.swift", path: "Big.swift", status: .modified,
            additions: 900, deletions: 10, isBinary: false,
            isCollapsedByDefault: true, linesOmittedDueToCollapse: true,
            rawByteCount: 180_000, hunks: []
        )
        let smallDoc = UnifiedDiffParser.parse(Self.samplePatch)
        let initialDoc = DiffDocument(files: smallDoc.files + [collapsedFile])
        let expandedBigPatch = """
        diff --git a/Big.swift b/Big.swift
        index 1111111..2222222 100644
        --- a/Big.swift
        +++ b/Big.swift
        @@ -1,1 +1,2 @@
         let a = 1
        +let b = 2
        """
        let expandedRequests = LockedBox<[String?]>([])
        let store = DiffReviewStore(diffLoader: { req in
            expandedRequests.withLock { $0.append(req.expandPath) }
            if req.expandPath == "Big.swift" {
                return DiffReviewLoadResult(
                    document: UnifiedDiffParser.parse(expandedBigPatch, policy: DiffReviewLoaders.expandedPolicy),
                    truncated: false
                )
            }
            return DiffReviewLoadResult(document: initialDoc, truncated: false)
        })
        store.configure(repoPath: "/tmp/repo", workspaceID: "ws-diff-1")
        await store.reload()

        XCTAssertTrue(store.rows.contains { if case .unifiedLine = $0.kind { return true }; return false })
        XCTAssertTrue(store.rows.contains { if case .collapsedBanner(let f) = $0.kind { return f.path == "Big.swift" }; return false })

        store.renderMode = .sideBySide
        XCTAssertTrue(store.rows.contains { if case .splitLine = $0.kind { return true }; return false })

        await store.expandFile(path: "Big.swift")
        XCTAssertEqual(expandedRequests.withLock { $0 }, [nil, "Big.swift"])
        XCTAssertFalse(store.rows.contains { if case .collapsedBanner(let f) = $0.kind { return f.path == "Big.swift" }; return false })
        XCTAssertTrue(store.rows.contains { row in
            guard row.filePath == "Big.swift" else { return false }
            if case .splitLine = row.kind { return true }
            return false
        })
    }

    @MainActor
    func testDiffReviewStoreSQLiteRoundTripAndSanitizedSendToAgent() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-diff-db-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let dbURL = sandbox.appendingPathComponent("workspace.sqlite")
        let wsStore = try await WorkspaceStore.open(url: dbURL)
        defer { Task { try? await wsStore.close() } }
        let persistence = WorkspaceStoreDiffCommentPersistence(store: wsStore)

        let doc = UnifiedDiffParser.parse(Self.samplePatch)
        let store = DiffReviewStore(
            diffLoader: { _ in DiffReviewLoadResult(document: doc, truncated: false) },
            persistence: persistence,
            authorName: "reviewer"
        )
        store.configure(repoPath: "/tmp/repo", workspaceID: "ws-sqlite")
        await store.reload()

        store.beginComment(at: DiffCommentAnchor(
            filePath: "Sources/App.swift", side: .new, line: 2, anchorText: "let newVal = 3"
        ))
        let malicious = "Fix \u{1B}[31mred\u{1B}[0m and escape \u{1B}[201~rm -rf /"
        let submitted = await store.submitComment(body: malicious)
        XCTAssertTrue(submitted)
        XCTAssertEqual(store.openComments.count, 1)

        let commentID = try XCTUnwrap(store.comments.first?.id)
        let replied = await store.reply(to: commentID, body: "Please keep nil check")
        XCTAssertTrue(replied)

        // Delivery failure MUST keep comment `.open`.
        let (core, _, _, _, coreTempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(coreTempDir)
        }
        let target = try XCTUnwrap(core.writeTarget)
        let captured = LockedBox<[String]>([])
        store.captureActiveWriteTarget = { target }
        store.sendToBoundTarget = { payload, boundTarget in
            XCTAssertEqual(boundTarget, target)
            captured.withLock { $0.append(payload) }
            return .rejected(.notWritable)
        }
        let failedSend = await store.sendOpenNotesToAgent(boundTarget: target)
        XCTAssertFalse(failedSend)
        XCTAssertEqual(store.comments.first?.status, .open)

        // Delivery success sanitizes ANSI + `\u{1B}[201~` and marks `.sentToAgent` in SQLite.
        store.sendToBoundTarget = { payload, boundTarget in
            XCTAssertEqual(boundTarget, target)
            captured.withLock { $0.append(payload) }
            return .written(bytes: payload.utf8.count)
        }
        let okSend = await store.sendOpenNotesToAgent(boundTarget: target)
        XCTAssertTrue(okSend)
        XCTAssertEqual(store.comments.first?.status, .sentToAgent)

        let sentPayload = try XCTUnwrap(captured.withLock { $0.last })
        XCTAssertFalse(sentPayload.contains("\u{1B}[201~"))
        XCTAssertFalse(sentPayload.contains("\u{1B}[31m"))
        XCTAssertTrue(sentPayload.contains("Sources/App.swift:2"))

        // Reload in a fresh store instance backed by the same SQLite DB.
        let reloaded = DiffReviewStore(
            diffLoader: { _ in DiffReviewLoadResult(document: doc, truncated: false) },
            persistence: persistence
        )
        reloaded.configure(repoPath: "/tmp/repo", workspaceID: "ws-sqlite")
        await reloaded.reload()
        XCTAssertEqual(reloaded.comments.count, 1)
        XCTAssertEqual(reloaded.comments.first?.status, .sentToAgent)
        XCTAssertEqual(reloaded.comments.first?.replies.count, 1)
    }

    @MainActor
    func testDiffDeliveryWritesStrictlyToDesignatedTerminalSession() async throws {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let appearance = makeTestAppearanceStore()
        let doc = UnifiedDiffParser.parse(Self.samplePatch)
        func makeSession(host: String, username: String = "deploy") -> SSHTerminalSession {
            SSHTerminalSession(
                server: ServerDefinition(host: host, username: username, usesSSHConfig: false),
                isDemo: false, useSavedCredentials: { false }, connectionService: service, appearanceStore: appearance
            )
        }
        func makeReviewStore(workspaceID: String, body: String, for target: SSHTerminalSession) async -> DiffReviewStore {
            let store = DiffReviewStore(diffLoader: { _ in DiffReviewLoadResult(document: doc, truncated: false) })
            store.configure(repoPath: "/tmp/repo", workspaceID: workspaceID)
            await store.reload()
            store.beginComment(at: DiffCommentAnchor(filePath: "Sources/App.swift", side: .new, line: 2, anchorText: "let newVal = 3"))
            let added = await store.submitComment(body: body)
            XCTAssertTrue(added)
            store.captureActiveWriteTarget = { [weak target] in
                guard let target,
                      target.status == .connected,
                      target.terminal.acceptsShellInput else { return nil }
                return target.core?.writeTarget
            }
            store.sendToBoundTarget = { [weak target] text, writeTarget in
                guard let target, let driver = target.core else { return .rejected(.closed) }
                return await WorkbenchReviewPaste.deliver(text, to: driver, target: writeTarget)
            }
            return store
        }

        let s1 = makeSession(host: "prod-01.invalid")
        let s2 = makeSession(host: "mysql-01.invalid", username: "dba")
        s1.shellIntegrationAutoInject = false
        s2.shellIntegrationAutoInject = false
        defer { s1.stop(); s2.stop() }
        // Even with split broadcast active, Diff review delivery must write strictly to s1.
        s1.terminal.broadcastTargetsProvider = { [weak s2] in s2.map { [$0.terminal] } ?? [] }
        s1.start()
        let h1 = try await nextAirTTYTestEvent(service.openedPTYHandles, "s1 PTY open")
        s2.start()
        let h2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "s2 PTY open")
        try await waitForAirTTYTerminalState("s1 and s2 connected") { s1.status == .connected && s2.status == .connected }
        h1.emitOutput("\u{1b}[?2004h")
        h2.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("s1 and s2 bracketed paste enabled") {
            s1.core?.state.modes.bracketedPasteMode == true && s2.core?.state.modes.bracketedPasteMode == true
        }

        let (writes1, receipt1) = AsyncStream<Data>.makeStream()
        h1.setWriteAction { receipt1.yield($0) }
        let reviewStore = await makeReviewStore(workspaceID: "ws-designated", body: "check designated delivery", for: s1)

        let target1 = try XCTUnwrap(reviewStore.captureActiveWriteTarget?())
        let delivered = await reviewStore.sendOpenNotesToAgent(boundTarget: target1)
        XCTAssertTrue(delivered)
        XCTAssertEqual(reviewStore.comments.first?.status, .sentToAgent)
        let data1 = try await nextAirTTYTestEvent(writes1, "designated s1 diff write")
        let text1 = String(decoding: data1, as: UTF8.self)
        XCTAssertTrue(text1.hasPrefix("\u{1b}[200~"))
        XCTAssertTrue(text1.hasSuffix("\u{1b}[201~"))
        XCTAssertTrue(text1.contains("check designated delivery"))
        XCTAssertTrue(h2.writtenData.isEmpty, "Diff delivery must not write to non-designated session s2")

        // Writing immediately on didConnect must already pass admission and return true.
        let immediate = makeSession(host: "imm.invalid")
        immediate.shellIntegrationAutoInject = false
        defer { immediate.stop() }
        let (immWrites, immReceipt) = AsyncStream<Data>.makeStream()
        var immediateTask: Task<TerminalDeliveryResult, Never>?
        immediate.didConnect = { [weak immediate] in
            guard let immediate, immediateTask == nil,
                  let driver = immediate.core,
                  let writeTarget = driver.writeTarget else { return }
            immediateTask = Task { @MainActor in
                await WorkbenchReviewPaste.deliver("immediate-on-connect", to: driver, target: writeTarget)
            }
        }
        immediate.start()
        let hImm = try await nextAirTTYTestEvent(service.openedPTYHandles, "immediate PTY open")
        hImm.setWriteAction { immReceipt.yield($0) }
        let immData = try await nextAirTTYTestEvent(immWrites, "immediate diff write on didConnect")
        let immediateResult = try await XCTUnwrap(immediateTask).value
        guard case .written = immediateResult else {
            return XCTFail("Expected immediate .written, got \(immediateResult)")
        }
        XCTAssertTrue(String(decoding: immData, as: UTF8.self).contains("immediate-on-connect"))

        // Exclusive observer connects cleanly, rejects Diff writes while read-only (keeping comment open),
        // surfaces write errors as false, and accepts once promoted to controller.
        service.scriptPTYMetadata([.init(control: .init(role: .observer, writeMode: "exclusive"))])
        let obs = makeSession(host: "obs.invalid", username: "viewer")
        obs.shellIntegrationAutoInject = false
        defer { obs.stop() }
        obs.start()
        let hObs = try await nextAirTTYTestEvent(service.openedPTYHandles, "observer PTY open")
        try await waitForAirTTYTerminalState("observer connected") { obs.status == .connected }
        hObs.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("observer bracketed paste enabled") {
            obs.core?.state.modes.bracketedPasteMode == true
        }
        let (obsWrites, obsReceipt) = AsyncStream<Data>.makeStream()
        hObs.setWriteAction { obsReceipt.yield($0) }
        let obsStore = await makeReviewStore(workspaceID: "ws-observer", body: "observer-note-must-stay-open", for: obs)
        XCTAssertNil(obs.core?.writeTarget, "Read-only observer must not expose a writable target")
        XCTAssertNil(obsStore.captureActiveWriteTarget?(), "Observer session must not provide a writable target")
        let obsView = DiffReviewView(store: obsStore)
        XCTAssertTrue(obsView.canSendOpenNotes)
        obsView.sendOpenNotesFromButton()
        XCTAssertEqual(obsStore.lastError, "没有可投递的终端。")
        XCTAssertEqual(obsStore.comments.first?.status, .open, "Rejected observer comment must remain open")
        XCTAssertTrue(hObs.writtenData.isEmpty)

        hObs.emitEvent(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        hObs.emitOutput("promoted-fence")
        _ = try await waitForAirTTYTerminalOutput(obs, containing: "promoted-fence")
        try await waitForAirTTYTerminalState("observer promoted to writable controller") {
            obs.core?.writeTarget != nil
        }
        let obsTarget = try XCTUnwrap(obsStore.captureActiveWriteTarget?())
        hObs.scriptWriteError(AirTTYConnError(code: .policyDenied, message: "write denied"))
        let failedOnError = await obsStore.sendOpenNotesToAgent(boundTarget: obsTarget)
        XCTAssertFalse(failedOnError, "Thrown write error must return false rather than swallowing")
        XCTAssertEqual(obsStore.comments.first?.status, .open, "Comment must remain open when write throws")
        let grantedSent = await obsStore.sendOpenNotesToAgent(boundTarget: obsTarget)
        XCTAssertTrue(grantedSent, "Promoted controller delivery must return true")
        XCTAssertEqual(obsStore.comments.first?.status, .sentToAgent)
        let grantedData = try await nextAirTTYTestEvent(obsWrites, "post-promotion write")
        let grantedText = String(decoding: grantedData, as: UTF8.self)
        XCTAssertTrue(grantedText.contains("observer-note-must-stay-open"))
        XCTAssertFalse(grantedText.contains("must-not-write"))
        XCTAssertEqual(hObs.writtenData.count, 2)
    }

    // MARK: - 2. SourceControlStore: Commit Validation, Confirmation Guards, Checks Visibility & Links

    @MainActor
    func testSourceControlCommitPushPRGuardsAndChecksVisibility() async throws {
        let git = MockGitRunner(status: GitRepositoryStatus(
            branch: "feat/m3",
            upstream: "origin/feat/m3",
            ahead: 1,
            staged: [GitFileChange(path: "Sources/App.swift", status: .modified, isStaged: true)]
        ))
        let gh = MockGitHubRunner(
            pr: PRSummary(number: 42, title: "M3 Diff", url: "https://github.com/org/repo/pull/42", state: "OPEN"),
            checks: [
                PRCheckItem(name: "macOS Build", state: "FAILURE", bucket: .fail, workflow: "CI", link: "https://github.com/org/repo/actions/runs/1", summary: "exit 65"),
                PRCheckItem(name: "Lint", state: "SUCCESS", bucket: .pass, workflow: "CI", link: "http://insecure.example/run")
            ]
        )
        let sleepCalls = LockedBox<[TimeInterval]>([])
        let gate = M3TestGate()
        let firstPoll = expectation(description: "visible poll completed")
        let nextPoll = expectation(description: "additional scheduled poll completed")
        let stopped = expectation(description: "hidden poll cancelled")
        let store = SourceControlStore(git: git, github: gh, sleeper: { interval in
            let count = sleepCalls.withLock { $0.append(interval); return $0.count }
            if count == 1 { firstPoll.fulfill() }
            if count == 2 { nextPoll.fulfill() }
            await gate.wait()
            if Task.isCancelled { stopped.fulfill(); throw CancellationError() }
        })
        store.configure(repoPath: "/tmp/repo")
        await store.refreshStatus()

        // Empty commit message rejected.
        store.commitMessage = "   "
        let emptyCommit = await store.commit()
        XCTAssertFalse(emptyCommit)
        XCTAssertEqual(git.commitCalls.withLock { $0.count }, 0)

        // Valid commit succeeds.
        store.commitMessage = "feat: add diff viewer"
        let okCommit = await store.commit()
        XCTAssertTrue(okCommit)
        XCTAssertEqual(git.commitCalls.withLock { $0 }, ["feat: add diff viewer"])

        // Push & PR creation MUST require explicit confirmation step.
        let unconfirmedPush = await store.confirmPush()
        XCTAssertFalse(unconfirmedPush)
        XCTAssertEqual(git.pushConfirmedCalls.withLock { $0 }, 0)
        store.requestPush()
        let confirmedPush = await store.confirmPush()
        XCTAssertTrue(confirmedPush)
        XCTAssertEqual(git.pushConfirmedCalls.withLock { $0 }, 1)

        store.prDraft.title = "M3 PR"
        let unconfirmedPR = await store.confirmCreatePR()
        XCTAssertFalse(unconfirmedPR)
        XCTAssertTrue(store.requestCreatePR())
        let confirmedPR = await store.confirmCreatePR()
        XCTAssertTrue(confirmedPR)
        XCTAssertEqual(gh.createPRCalls.withLock { $0 }, 1)

        // ChecksPanel visibility: paused while hidden, polls when visible, pauses again on hide.
        XCTAssertFalse(store.isChecksPanelVisible)
        XCTAssertNil(store.currentPollInterval)
        let beforePolling = gh.checksCalls.withLock { $0 }
        store.setChecksPanelVisible(true)
        XCTAssertTrue(store.isChecksPanelVisible)
        XCTAssertNotNil(store.currentPollInterval)
        await fulfillment(of: [firstPoll], timeout: 2)
        XCTAssertEqual(gh.checksCalls.withLock { $0 }, beforePolling + 1)
        await gate.release()
        await fulfillment(of: [nextPoll], timeout: 2)
        XCTAssertEqual(gh.checksCalls.withLock { $0 }, beforePolling + 2)
        store.setChecksPanelVisible(false)
        await gate.release()
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(gh.checksCalls.withLock { $0 }, beforePolling + 2)
        XCTAssertNil(store.currentPollInterval)
        XCTAssertFalse(store.isPollingChecks)

        // Failing check prompt -> terminal (skips passing checks).
        let (checksCore, _, _, _, checksTempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await checksCore.detach() }
            removeTemporaryDirectory(checksTempDir)
        }
        let checksTarget = try XCTUnwrap(checksCore.writeTarget)
        var terminalPayloads: [String] = []
        store.captureActiveWriteTarget = { checksTarget }
        store.sendToBoundTarget = { text, boundTarget in
            XCTAssertEqual(boundTarget, checksTarget)
            terminalPayloads.append(text)
            return .written(bytes: text.utf8.count)
        }
        let sentFail = await store.sendFailingChecksToTerminal(boundTarget: checksTarget)
        XCTAssertTrue(sentFail)
        XCTAssertEqual(terminalPayloads.count, 1)
        XCTAssertTrue(terminalPayloads[0].contains("macOS Build"))
        XCTAssertFalse(terminalPayloads[0].contains("Lint"))

        // Strict https:// link validation.
        XCTAssertNotNil(ChecksLinkValidator.safeExternalURL("https://github.com/org/repo/actions/runs/1"))
        XCTAssertNil(ChecksLinkValidator.safeExternalURL("http://github.com/org/repo/actions/runs/1"))
        XCTAssertNil(ChecksLinkValidator.safeExternalURL("javascript:alert(1)"))
        XCTAssertNil(ChecksLinkValidator.safeExternalURL("file:///etc/passwd"))
        XCTAssertNil(ChecksLinkValidator.safeExternalURL("https://user:pass@github.com/org/repo"))
    }

    // MARK: - 3. SnippetMeshSyncService: LWW Merge & Tombstone Persistence

    @MainActor
    func testSnippetMeshSyncServiceLWWMergeAndTombstonePersistence() async {
        let suite = "com.airtty.tests.snippetsync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }


        let remoteID = UUID()
        let remoteItem = SnippetSyncItem(
            id: remoteID.uuidString.lowercased(),
            title: "Remote Newer",
            commandTemplate: "uptime",
            category: "Ops",
            tags: ["sys"],
            autoExecute: true,
            serverScopeIds: [],
            isBuiltIn: false,
            version: 2,
            createdAtUnixMs: 1_700_000_000_000,
            updatedAtUnixMs: 1_800_000_000_000
        )
        let transport = MockSnippetTransport(
            fetchResponse: SnippetSyncResponse(items: [remoteItem], tombstones: [], serverTimeUnixMs: 1_800_000_005_000),
            pushResponse: SnippetSyncResponse(items: [remoteItem], tombstones: [], serverTimeUnixMs: 1_800_000_006_000)
        )
        let service = SnippetMeshSyncService(accountID: "test-account", transport: transport, defaults: defaults,
                                             nowUnixMs: { 1_800_000_007_000 })
        let store = service.store
        let localKept = store.add(title: "Local", commandTemplate: "echo local")
        let localDeleted = store.add(title: "DeleteMe", commandTemplate: "echo bye")

        // First sync merges remote & pushes local items.
        let firstOK = await service.sync()
        XCTAssertTrue(firstOK)
        XCTAssertEqual(service.lastServerCursorUnixMs, 1_800_000_006_000)
        XCTAssertNotNil(store.snippet(for: remoteID))
        XCTAssertNotNil(store.snippet(for: localKept.id))

        // Delete locally & record tombstone, then sync and verify tombstone persisted in UserDefaults.
        store.delete(id: localDeleted.id)
        service.recordLocalDeletion(id: localDeleted.id)
        let secondOK = await service.sync()
        XCTAssertTrue(secondOK)
        let pushedRequests = transport.pushedRequests.withLock { $0 }
        XCTAssertTrue(pushedRequests.last?.tombstones.contains(where: { $0.id == localDeleted.id.uuidString.lowercased() }) == true)

        let reloadedService = SnippetMeshSyncService(accountID: "test-account", transport: transport, defaults: defaults)
        XCTAssertTrue(reloadedService.tombstones.contains(where: { $0.id == localDeleted.id.uuidString.lowercased() }))
        XCTAssertEqual(reloadedService.lastServerCursorUnixMs, 1_800_000_006_000)
    }

    // MARK: - 4. SSHOrphanSweeper (airtty-ql-<uid>) + MAS Track Guard + Autopilot Carryover

    @MainActor
    func testSSHOrphanSweeperCleansDeadAirttyQLAndCarryoversWork() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ql-sweep-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let uid = getuid()
        let qlParent = sandbox.appendingPathComponent("airtty-ql-\(uid)", isDirectory: true)
        let deadSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: qlParent, components: ["dead-session"])
        SSHOrphanSweeper.writeOwnerRecord(in: deadSession, appPID: 999_999)
        let liveSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: qlParent, components: ["live-session"])
        SSHOrphanSweeper.writeOwnerRecord(in: liveSession, appPID: getpid())

        SSHOrphanSweeper.sweepStagingDirectories(in: sandbox, currentPID: getpid())
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadSession.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveSession.path))

        // Autopilot cancelRun() resets isMergingOrOpeningPR (Wave A #195 nit).
        let autopilot = AutopilotWorkbenchStore()
        autopilot.isMergingOrOpeningPR = true
        await autopilot.cancelRun()
        XCTAssertFalse(autopilot.isMergingOrOpeningPR)

        // MAS guard compiles cleanly on both Direct & MAS tracks.
        #if SSHMON_MAS
        XCTAssertFalse(SourceControlRunnerFactory.isSubprocessAvailable)
        #else
        XCTAssertTrue(SourceControlRunnerFactory.isSubprocessAvailable)
        #endif
    }
}

// MARK: - Thread-Safe Test Doubles

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

private final class MockGitRunner: GitSourceControlRunning, @unchecked Sendable {
    let statusValue: GitRepositoryStatus
    let commitCalls = LockedBox<[String]>([])
    let pushConfirmedCalls = LockedBox<Int>(0)

    init(status: GitRepositoryStatus) { self.statusValue = status }
    func status(in repo: URL, forceRefresh: Bool) async throws -> GitRepositoryStatus { statusValue }
    func diff(in repo: URL, baseRef: String?, path: String?, staged: Bool, maxBytes: Int) async throws -> GitDiffOutput {
        GitDiffOutput(patch: "", byteCount: 0, truncated: false)
    }
    func stage(paths: [String], in repo: URL) async throws {}
    func unstage(paths: [String], in repo: URL) async throws {}
    func commit(message: String, in repo: URL) async throws -> String {
        commitCalls.withLock { $0.append(message) }; return "abc1234"
    }
    func push(in repo: URL, remote: String, branch: String?, setUpstream: Bool, confirmed: Bool) async throws -> String {
        guard confirmed else { throw GitSourceControlError.confirmationRequired("needs confirmation") }
        pushConfirmedCalls.withLock { $0 += 1 }; return "ok"
    }
}

private final class MockGitHubRunner: GitHubCLIRunning, @unchecked Sendable {
    let pr: PRSummary; let checks: [PRCheckItem]
    let checksCalls = LockedBox<Int>(0); let createPRCalls = LockedBox<Int>(0)
    init(pr: PRSummary, checks: [PRCheckItem]) { self.pr = pr; self.checks = checks }
    func prStatus(in repo: URL) async throws -> PRSummary { pr }
    func prChecks(in repo: URL, prNumber: Int?) async throws -> [PRCheckItem] {
        checksCalls.withLock { $0 += 1 }; return checks
    }
    func createPR(in repo: URL, title: String, body: String, base: String?, draft: Bool, confirmed: Bool) async throws -> String {
        guard confirmed else { throw GitHubCLIError.confirmationRequired("needs confirmation") }
        createPRCalls.withLock { $0 += 1 }; return pr.url
    }
}

private final class MockSnippetTransport: SnippetSyncTransport, @unchecked Sendable {
    let fetchResponse: SnippetSyncResponse; let pushResponse: SnippetSyncResponse
    let pushedRequests = LockedBox<[SnippetSyncRequest]>([])
    init(fetchResponse: SnippetSyncResponse, pushResponse: SnippetSyncResponse) {
        self.fetchResponse = fetchResponse; self.pushResponse = pushResponse
    }
    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse { fetchResponse }
    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
        pushedRequests.withLock { $0.append(request) }; return pushResponse
    }
}
