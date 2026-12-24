import SSHMonTestSupport
import CryptoKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// Security, wire-parity & concurrency regression tests covering `#232` review findings.
final class M4OrchestrationSecurityTests: XCTestCase {
    private static let fixedNowMs: Int64 = 1_765_000_000_000

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-m4-sec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func assertAPI401(_ block: () throws -> Any) {
        do {
            _ = try block()
            XCTFail("Expected MeshIPCError.apiError(statusCode: 401)")
        } catch let MeshIPCError.apiError(code, _) {
            XCTAssertEqual(code, 401)
        } catch {
            XCTFail("Expected 401 apiError, got \(error)")
        }
    }

    // MARK: - HIGH #1: identity.json O_NOFOLLOW, fstat, <= 64 KiB, publicKey cross-check

    func testIdentityLoaderAcceptsValidGo64ByteIdentityAndSignsVerifiably() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = Curve25519.Signing.PrivateKey()
        var go64 = Data(key.rawRepresentation)
        go64.append(key.publicKey.rawRepresentation)
        let payload: [String: Any] = [
            "nodeId": "node-mac-01",
            "privateKey": go64.base64EncodedString(),
            "publicKey": key.publicKey.rawRepresentation.base64EncodedString()
        ]
        let raw = try JSONSerialization.data(withJSONObject: payload)
        try raw.write(to: dir.appendingPathComponent("identity.json"))

        let loaded = try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: dir)
        XCTAssertEqual(loaded.nodeId, "node-mac-01")
        XCTAssertEqual(loaded.key.publicKey.rawRepresentation, key.publicKey.rawRepresentation)

        let msg = Data("airtty-gate-v1:\ng1\ntrue\nok\nn1\n1765000000000".utf8)
        let (deviceId, sigB64URL) = try OrchestrationBackend.signEd25519(msg, key: loaded.key, deviceId: loaded.nodeId)
        XCTAssertEqual(deviceId, "node-mac-01")
        XCTAssertFalse(sigB64URL.contains("+"))
        XCTAssertFalse(sigB64URL.contains("/"))
        XCTAssertFalse(sigB64URL.contains("="))

        var padded = sigB64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = padded.count % 4
        if rem > 0 { padded += String(repeating: "=", count: 4 - rem) }
        let sigData = try XCTUnwrap(Data(base64Encoded: padded))
        XCTAssertTrue(key.publicKey.isValidSignature(sigData, for: msg))
    }

    func testIdentityLoaderRejectsSymlinkOversizedAndMismatchedKeysWith401() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = Curve25519.Signing.PrivateKey()
        let keyB = Curve25519.Signing.PrivateKey()

        // 1. Symlink rejected via O_NOFOLLOW.
        let target = dir.appendingPathComponent("real.json")
        var valid64 = Data(keyA.rawRepresentation); valid64.append(keyA.publicKey.rawRepresentation)
        try JSONSerialization.data(withJSONObject: ["nodeId": "n1", "privateKey": valid64.base64EncodedString()]).write(to: target)
        let link = dir.appendingPathComponent("identity.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        assertAPI401 { try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: dir) }
        try FileManager.default.removeItem(at: link)

        // 2. Oversized (> 64 KiB) file rejected.
        let big = Data(repeating: 0x20, count: OrchestrationBackend.maxIdentityFileBytes + 1)
        try big.write(to: link)
        assertAPI401 { try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: dir) }

        // 3. Mismatched embedded 64-byte public suffix rejected.
        var badSuffix = Data(keyA.rawRepresentation); badSuffix.append(keyB.publicKey.rawRepresentation)
        try JSONSerialization.data(withJSONObject: ["nodeId": "n1", "privateKey": badSuffix.base64EncodedString()]).write(to: link)
        assertAPI401 { try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: dir) }

        // 4. Mismatched optional JSON publicKey field rejected.
        try JSONSerialization.data(withJSONObject: [
            "nodeId": "n1",
            "privateKey": valid64.base64EncodedString(),
            "publicKey": keyB.publicKey.rawRepresentation.base64EncodedString()
        ]).write(to: link)
        assertAPI401 { try OrchestrationBackend.loadRegisteredEd25519Identity(stateDirectory: dir) }
    }

    // MARK: - HIGH #2: AIOps Command Sanitization, Alert Presenting Draft & Double-Submit

    @MainActor
    func testAIOpsFixSanitizerExplicitDraftAndDoubleSubmitGuard() async throws {
        // Strips ANSI CSI + bracketed-paste escapes cleanly.
        XCTAssertEqual(
            OrchestrationPanelState.sanitizeAIOpsFixCommand("sudo journalctl \u{1B}[31m--vacuum-size=500M\u{1B}[0m\u{1B}[201~"),
            "sudo journalctl --vacuum-size=500M"
        )
        // Rejects newlines (incl. inside OSC), CR, U+2028/U+2029, NUL, DEL, bare C0, and bidi controls pre-strip.
        for bad in ["ls\nrm -rf /", "ls\rwhoami", "ls\u{2028}id", "ls\u{2029}id", "ls \u{202E}txt", "ls\u{0000}x", "ls\u{007F}x", "ls\u{0007}x", "\u{1B}]0;t\nx\u{0007}ls", "   "] {
            XCTAssertNil(OrchestrationPanelState.sanitizeAIOpsFixCommand(bad), "Must fail closed on: \(bad.debugDescription)")
        }

        let (core, _, _, _, tempDir) = try await makeRealCoreForInputTests()
        defer {
            Task { await core.detach() }
            removeTemporaryDirectory(tempDir)
        }
        let target = try XCTUnwrap(core.writeTarget)
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        var pasted: [String] = []
        store.captureActiveWriteTarget = { target }
        store.onPasteFixToBoundTarget = { cmd, boundTarget in
            XCTAssertEqual(boundTarget, target)
            pasted.append(cmd)
            return .written(bytes: cmd.utf8.count)
        }

        // Rejects control chars in card.id / card.nodeId.
        let badCard = AIOpsDiagnosticCard(
            id: "card\ninj", incidentId: "i1", nodeId: "node-1", metricKind: "disk",
            summaryRedacted: "s", confidence: 0.8, createdAtUnixMs: Self.fixedNowMs
        )
        store.requestFixCommandApproval(card: badCard, suggestion: AIOpsFixSuggestion(command: "df -h"))
        XCTAssertNil(store.pendingFixApproval)

        // Explicit draft succeeds even after SwiftUI .alert dismisses pendingFixApproval synchronously.
        let goodCard = try XCTUnwrap(store.diagnosticCards.first)
        let dirtyFix = AIOpsFixSuggestion(command: "sudo \u{1B}[32msystemctl reload nginx\u{1B}[0m")
        store.requestFixCommandApproval(card: goodCard, suggestion: dirtyFix)
        let captured = try XCTUnwrap(store.pendingFixApproval)
        XCTAssertEqual(captured.sanitizedCommand, "sudo systemctl reload nginx")
        store.pendingFixApproval = nil // simulate SwiftUI alert dismissal before Task starts

        // Concurrent double-submit guard.
        store.isConfirmingFixApproval = true
        let blocked = await store.confirmAndPastePendingFix(captured)
        XCTAssertFalse(blocked)
        XCTAssertTrue(pasted.isEmpty)
        store.isConfirmingFixApproval = false

        let ok = await store.confirmAndPastePendingFix(captured)
        XCTAssertTrue(ok)
        XCTAssertEqual(pasted, ["sudo systemctl reload nginx"])
        XCTAssertEqual(store.pastedFixCommandsCount, 1)
    }

    // MARK: - HIGH #3 & MEDIUM #4/#6/#8: Wire Parity, Rune Count, 404/429, Branch, Re-lookup & 64 KiB Cap

    @MainActor
    func testGoWireParityRuneCount404_429HandoffBranchBotRelookupAnd64KiBCap() async throws {
        // Go score.go pressure action & reject-reason codes.
        XCTAssertTrue(WorkbenchDAGStatusPalette.isSleepIdleWorktreeAction("sleep_idle_worktree"))
        XCTAssertTrue(WorkbenchDAGStatusPalette.isSleepIdleWorktreeAction("sleep_oldest_idle_worktree"))
        XCTAssertFalse(WorkbenchDAGStatusPalette.isSleepIdleWorktreeAction("pause_next_dag_wave"))
        XCTAssertEqual(WorkbenchDAGStatusPalette.rejectReasonLabel("free_disk_below_2gib"), "磁盘 < 2 GB")
        XCTAssertEqual(WorkbenchDAGStatusPalette.rejectReasonLabel("free_mem_below_512mib"), "内存 < 512 MB")
        XCTAssertEqual(WorkbenchDAGStatusPalette.rejectReasonLabel("cpu_load_saturated"), "CPU ≥ 98%")

        // 85x "e\u{0301}" == 85 grapheme clusters, 170 Unicode scalars (> 128 runes!), 255 UTF-8 bytes.
        let decomposed = String(repeating: "e\u{0301}", count: 85)
        XCTAssertEqual(decomposed.count, 85)
        XCTAssertEqual(decomposed.unicodeScalars.count, 170)

        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let gate = try XCTUnwrap(store.pendingGates.first)
        let runeOk = await store.resolveGate(gate, allow: true, selectedOption: decomposed)
        XCTAssertFalse(runeOk)
        XCTAssertTrue(store.lastError?.contains("128") == true)

        // 410 expiry transitions waitingGate node to .needsAttention (Go dag.go:1135 parity).
        var backend410 = backend
        backend410.resolveDecisionGate = { _ in throw MeshIPCError.apiError(statusCode: 410, message: "expired") }
        let store410 = OrchestrationWorkbenchStore(backend: backend410, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        let g410 = try XCTUnwrap(store410.pendingGates.first)
        _ = await store410.resolveGate(g410, allow: true, selectedOption: "并发建索引 (推荐)")
        XCTAssertEqual(store410.selectedRun?.nodes.first(where: { $0.id == "n-staging-migrate" })?.status, .needsAttention)

        // Blank nodeId + 404 / 429 mapping in triggerManualTriage.
        store.allowReadOnlyTriageAgent = true
        let blankRes = await store.triggerManualTriage(bot: nil, nodeId: "   ", commands: ["df -h"])
        XCTAssertNil(blankRes)

        for (code, token) in [(404, "404"), (429, "429")] {
            var errBackend = backend
            errBackend.triggerAIOpsTriage = { _ in throw MeshIPCError.apiError(statusCode: code, message: "err") }
            let errStore = OrchestrationWorkbenchStore(backend: errBackend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
            errStore.allowReadOnlyTriageAgent = true
            let res = await errStore.triggerManualTriage(bot: nil, nodeId: "staging-arm-03", commands: ["df -h"])
            XCTAssertNil(res)
            XCTAssertTrue(errStore.lastError?.contains(token) == true)
        }

        // Handoff branch validation (airtty/handoff-* prefix & safe git ref).
        XCTAssertTrue(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-2026-01"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("main"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-a..b"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-a/.hidden"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-a.lock/b"))
        XCTAssertFalse(OrchestrationPanelState.isValidHandoffBranch("airtty/handoff-a$b"))
        let badBranch = await store.prepareHandoff(repoRoot: "/tmp/repo", targetNodeId: "gpu-box-01", branch: "feat/evil")
        XCTAssertNil(badBranch)

        // 64 KiB scalar-boundary UTF-8 clamping on soulMarkdown & memoryMarkdown (3-byte CJK scalars).
        let hugeCJK = String(repeating: "巡", count: 30_000) // 90,000 UTF-8 bytes
        store.soulMarkdown = hugeCJK
        store.memoryMarkdown = hugeCJK
        XCTAssertLessThanOrEqual(store.soulMarkdown.utf8.count, OrchestrationPanelState.maxPersonaMarkdownBytes)
        XCTAssertLessThanOrEqual(store.memoryMarkdown.utf8.count, OrchestrationPanelState.maxPersonaMarkdownBytes)
        XCTAssertEqual(store.soulMarkdown.utf8.count % 3, 0)
    }

    @MainActor
    func testToggleBotAutoTriggerSafelyRelooksUpAfterConcurrentShrink() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        var backend = OrchestrationBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        backend.saveAIOpsBot = { bot in
            entered.continuation.yield(())
            for await _ in gate.stream { break }
            return bot
        }
        let store = OrchestrationWorkbenchStore(backend: backend, defaults: nil, nowMs: { Self.fixedNowMs }).makePanel()
        guard let lastBot = store.bots.last else { return XCTFail("Missing demo bots") }

        let task = Task { await store.toggleBotAutoTrigger(botID: lastBot.id, enabled: true) }
        try await nextAirTTYTestEvent(entered.stream, "backend save entered")
        // Shrink bots while saveAIOpsBot is suspended — previously crashed/overwrote stale index!
        store.bots = [lastBot]
        gate.continuation.yield()
        gate.continuation.finish()
        await task.value
        XCTAssertEqual(store.bots.first?.id, lastBot.id)
        XCTAssertEqual(store.bots.first?.autoTriggerEnabled, true)
    }
}
