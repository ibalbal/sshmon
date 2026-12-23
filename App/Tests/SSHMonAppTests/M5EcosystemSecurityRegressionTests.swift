import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// Regression tests covering adversarial review findings #1–#7 on M5 macOS Ecosystem UI.
final class M5EcosystemSecurityRegressionTests: XCTestCase {
    private static let fixedNowMs: Int64 = 1_765_200_000_000

    private actor Signal {
        private var cont: CheckedContinuation<Void, Never>?
        private var opened = false
        func wait() async {
            if opened { return }
            await withCheckedContinuation { c in
                if opened { c.resume() } else { cont = c }
            }
        }
        func open() {
            opened = true
            cont?.resume()
            cont = nil
        }
    }

    // MARK: - #1: isSavingCollab must never freeze true when collabGen advances mid-save

    @MainActor
    func testIsSavingCollabNeverFreezesWhenInterruptedMidSave() async {
        let saveStarted = Signal()
        let releaseSave = Signal()
        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.putShareCollab = { policy, _ in
            await saveStarted.open()
            await releaseSave.wait()
            return policy
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        store.selectedShareId = "share-a"
        store.setCollabMode(.collabApprove)

        let saveTask = Task { @MainActor in await store.saveCollabPolicy() }
        await saveStarted.wait()
        XCTAssertTrue(store.isSavingCollab)

        // Mutating mode mid-save bumps collabGen and must immediately unfreeze saving.
        store.setCollabMode(.readonlySpectate)
        XCTAssertFalse(store.isSavingCollab)

        await releaseSave.open()
        _ = await saveTask.value
        XCTAssertFalse(store.isSavingCollab)
        XCTAssertEqual(store.activeCollabPolicyForSelectedShare?.mode, .readonlySpectate, "Stale save must not overwrite newer toggle")
    }

    // MARK: - #2: isLoadingAudit must never freeze true when refreshGovernance interrupts reloadAuditEntries

    @MainActor
    func testIsLoadingAuditResetsWhenRefreshGovernanceInterruptsReload() async {
        let auditStarted = Signal()
        let releaseAudit = Signal()
        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()

        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.listTeamAudit = { tid, _, _, _, _ in
            counter.calls += 1
            if counter.calls == 1 {
                await auditStarted.open()
                await releaseAudit.wait()
            }
            return TeamAuditResponse(entries: EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: Self.fixedNowMs).reversed(), nextBeforeSeq: 0)
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        store.teams = EcosystemDemoFixtures.makeTeams(nowMs: Self.fixedNowMs)
        store.selectedTeamId = EcosystemDemoFixtures.coreTeamID

        let reloadTask = Task { @MainActor in await store.reloadAuditEntries() }
        await auditStarted.wait()
        XCTAssertTrue(store.isLoadingAudit)

        await store.refreshGovernance()
        XCTAssertFalse(store.isLoadingAudit, "refreshGovernance must reset isLoadingAudit when bumping auditGen")

        await releaseAudit.open()
        await reloadTask.value
        XCTAssertFalse(store.isLoadingAudit)
    }

    // MARK: - #3: Stale cross-share collabPolicy never renders or PUTs against wrong shareId

    @MainActor
    func testCrossShareCollabPolicyNeverMutatesWrongShareID() async {
        final class PutCapture: @unchecked Sendable { var putShareIDs: [String] = []; var putModes: [ShareCollabMode] = [] }
        let cap = PutCapture()
        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.getShareCollab = { sid in
            if sid == "share-missing" { throw EcosystemError.mapHTTPStatus(404, rawMessage: "not found") }
            return ShareCollabPolicy(shareId: sid, mode: .collabApprove, allowApprovalTierA: true, allowApprovalTierB: true)
        }
        backend.putShareCollab = { policy, _ in
            cap.putShareIDs.append(policy.shareId)
            cap.putModes.append(policy.mode)
            return policy
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        await store.loadShareCollab(shareId: "share-one")
        XCTAssertEqual(store.activeCollabPolicyForSelectedShare?.mode, .collabApprove)

        // Switching to a share whose GET returns 404 must clear stale share-one policy.
        await store.loadShareCollab(shareId: "share-missing")
        XCTAssertNil(store.activeCollabPolicyForSelectedShare)
        XCTAssertNil(store.collabPolicy)

        // Reload share-one, then simulate user editing TextField directly to share-two without pressing Load.
        await store.loadShareCollab(shareId: "share-one")
        store.selectedShareId = "share-two"
        XCTAssertNil(store.activeCollabPolicyForSelectedShare)
        let saved = await store.saveCollabPolicy()
        XCTAssertTrue(saved)
        XCTAssertEqual(cap.putShareIDs, ["share-two"], "Must PUT share-two, never stale share-one")
        XCTAssertEqual(cap.putModes, [.readonlySpectate], "Unloaded share must default fail-closed to readonly_spectate")

        // syncAccountContext switching active share ID clears mismatched collabPolicy.
        store.syncAccountContext(accountKey: "1|https://api.sshmon.com|u1", shareIds: ["share-two"])
        store.setCollabMode(.collabApprove)
        store.syncAccountContext(accountKey: "1|https://api.sshmon.com|u1", shareIds: ["share-three"])
        XCTAssertEqual(store.selectedShareId, "share-three")
        XCTAssertNil(store.collabPolicy)
    }

    // MARK: - #4: Strict HTTPS / loopback-only HTTP, empty serverUrl fail-closed, token control-char check

    func testGovernanceURLAndSessionFileSecurityGuards() async throws {
        XCTAssertNotNil(EcosystemGovernancePath.validateSecureServerURL("https://api.sshmon.com"))
        XCTAssertNotNil(EcosystemGovernancePath.validateSecureServerURL("http://127.0.0.1:8090"))
        XCTAssertNotNil(EcosystemGovernancePath.validateSecureServerURL("http://localhost:8090"))
        XCTAssertNotNil(EcosystemGovernancePath.validateSecureServerURL("http://[::1]:8090"))

        // Reject cleartext mDNS *.local, LAN IPs, public HTTP, userinfo, query/fragment.
        XCTAssertNil(EcosystemGovernancePath.validateSecureServerURL("http://studio.local:8090"))
        XCTAssertNil(EcosystemGovernancePath.validateSecureServerURL("http://192.168.1.20:8090"))
        XCTAssertNil(EcosystemGovernancePath.validateSecureServerURL("http://203.0.113.10:8090"))
        XCTAssertNil(EcosystemGovernancePath.validateSecureServerURL("https://user:pass@api.sshmon.com"))
        XCTAssertNil(EcosystemGovernancePath.validateSecureServerURL("https://api.sshmon.com?foo=1"))

        XCTAssertTrue(EcosystemGovernancePath.isValidBearerToken("eyJhbGciOi.payload.sig-1_2"))
        XCTAssertFalse(EcosystemGovernancePath.isValidBearerToken("tok\r\nX-Injected: 1"))
        XCTAssertFalse(EcosystemGovernancePath.isValidBearerToken("tok with space"))
        XCTAssertFalse(EcosystemGovernancePath.isValidBearerToken(""))

        // Empty serverUrl in session.json must fail closed (no fallback host leak).
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("m5-sess-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(#"{"loggedIn":true,"serverUrl":"","accessToken":"valid.jwt.token"}"#.utf8)
            .write(to: tmp.appendingPathComponent("session.json"))

        let client = EcosystemGovernanceHTTPClient.fromDaemonState(stateDirectory: tmp)
        do {
            let _: TeamsResponse = try await client.send(method: "GET", urlBuilder: EcosystemGovernancePath.teams)
            XCTFail("Empty serverUrl in session.json must fail closed")
        } catch let err as EcosystemError {
            if case .notAuthenticated = err { /* expected */ } else {
                XCTFail("Expected notAuthenticated, got \(err)")
            }
        }

        // HTTP 410 maps cleanly to .gone.
        if case .gone = EcosystemError.mapHTTPStatus(410, rawMessage: "revoked") { /* expected */ } else {
            XCTFail("Expected HTTP 410 -> .gone")
        }
    }

    // MARK: - #5: refreshGovernance clears selectedTeamId & stale state on team removal

    @MainActor
    func testRefreshGovernanceClearsSelectedTeamWhenRemoved() async {
        final class StateBox: @unchecked Sendable { var teams: [TeamSummary] = [] }
        let box = StateBox()
        box.teams = EcosystemDemoFixtures.makeTeams(nowMs: Self.fixedNowMs)

        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.listTeams = { box.teams }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        await store.refreshGovernance()
        XCTAssertEqual(store.selectedTeamId, EcosystemDemoFixtures.coreTeamID)
        XCTAssertFalse(store.members.isEmpty)

        // Removed from all teams -> selectedTeamId MUST become nil and team-scoped rows cleared.
        box.teams = []
        await store.refreshGovernance()
        XCTAssertNil(store.selectedTeamId)
        XCTAssertTrue(store.members.isEmpty)
        XCTAssertTrue(store.auditEntries.isEmpty)
    }

    // MARK: - #6: dualAuditStatus distinguishes local-only & server-only & pins beforeSeq on concurrent append

    @MainActor
    func testDualAuditStatusLocalOnlyServerOnlyAndLeadingAtActorFilter() async {
        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.verifyTeamAudit = { _ in throw EcosystemError.mapHTTPStatus(404, rawMessage: "not implemented") }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        store.teams = EcosystemDemoFixtures.makeTeams(nowMs: Self.fixedNowMs)
        store.selectedTeamId = EcosystemDemoFixtures.coreTeamID
        await store.verifyAuditChain()

        if case let .localOnlyVerified(count, _) = store.dualAuditStatus {
            XCTAssertEqual(count, 5)
        } else {
            XCTFail("Expected localOnlyVerified when server returns 404, got \(store.dualAuditStatus)")
        }

        // Oversized >2000 chain (nextBeforeSeq stays >0 after 10 pages) reports serverOnlyVerified without false #1 break.
        var bigBackend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        bigBackend.isDemo = false
        bigBackend.verifyTeamAudit = { tid in
            AuditChainVerification(teamId: tid, valid: true, checkedCount: 2_500, headSeq: 2_500, headHash: String(repeating: "a", count: 64))
        }
        bigBackend.listTeamAudit = { tid, _, _, beforeSeq, _ in
            let next = beforeSeq > 200 ? beforeSeq - 200 : 2_300
            let sample = EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: Self.fixedNowMs).prefix(1)
            return TeamAuditResponse(entries: Array(sample), nextBeforeSeq: next)
        }
        let bigStore = EcosystemWorkbenchStore(backend: bigBackend, nowMs: { Self.fixedNowMs }).makePanel()
        bigStore.teams = EcosystemDemoFixtures.makeTeams(nowMs: Self.fixedNowMs)
        bigStore.selectedTeamId = EcosystemDemoFixtures.coreTeamID
        await bigStore.verifyAuditChain()
        if case let .serverOnlyVerified(count, _) = bigStore.dualAuditStatus {
            XCTAssertEqual(count, 2_500)
        } else {
            XCTFail("Expected serverOnlyVerified on >2000 audit chain, got \(bigStore.dualAuditStatus)")
        }

        // Leading '@' stripped in actor filter.
        XCTAssertEqual(EcosystemPanelState.normalizedActorFilter("  @hana "), "hana")
    }

    // MARK: - #7: Multi-entry transcript copy preserves entries beyond 4 KiB while redacting each block

    func testMultiEntryRedactedCopyExceedsSingleEntry4KiBCap() {
        let blockA = String(repeating: "A", count: 3_000) + " Bearer secret_tok_alpha12345"
        let blockB = String(repeating: "B", count: 3_000) + " sk-proj-secretBeta12345678"
        let formatted = EcosystemPalette.formatRedactedBlocks([blockA, blockB])
        XCTAssertGreaterThan(formatted.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertTrue(formatted.contains(String(repeating: "B", count: 2_000)))
        XCTAssertFalse(formatted.contains("secret_tok_alpha12345"))
        XCTAssertFalse(formatted.contains("sk-proj-secretBeta12345678"))
    }
}
