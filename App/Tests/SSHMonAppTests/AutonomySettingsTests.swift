import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SwiftUI
import XCTest
@testable import SSHMonApp

private actor MockAutonomyIPCClient: AutonomyIPCClientProtocol {
    var storedDefaults: GlobalAutonomyDefaults
    var shouldFail = false
    var fetchCount = 0
    var updateHistory: [GlobalAutonomyDefaults] = []
    private var fetchGate: CheckedContinuation<Void, Never>?
    private var fetchEnteredWaiter: CheckedContinuation<Void, Never>?
    private var fetchDidEnter = false
    private var holdNextFetch = false

    init(defaults: GlobalAutonomyDefaults = .lockedDefault, shouldFail: Bool = false) {
        self.storedDefaults = defaults
        self.shouldFail = shouldFail
    }

    func setShouldFail(_ fail: Bool) { shouldFail = fail }
    func armFetchGate() { holdNextFetch = true; fetchDidEnter = false }
    func waitUntilFetchEntered() async {
        if fetchDidEnter { return }
        await withCheckedContinuation { cont in fetchEnteredWaiter = cont }
    }
    func releaseFetchGate() { fetchGate?.resume(); fetchGate = nil }
    func snapshotCounts() -> (fetches: Int, updates: [GlobalAutonomyDefaults]) { (fetchCount, updateHistory) }

    func fetchAutonomyDefaults(timeout: TimeInterval) async throws -> GlobalAutonomyDefaults {
        fetchCount += 1
        if holdNextFetch {
            holdNextFetch = false
            fetchDidEnter = true
            fetchEnteredWaiter?.resume()
            fetchEnteredWaiter = nil
            await withCheckedContinuation { cont in fetchGate = cont }
        }
        if shouldFail { throw URLError(.cannotConnectToHost) }
        return storedDefaults
    }

    func updateAutonomyDefaults(_ defaults: GlobalAutonomyDefaults, timeout: TimeInterval) async throws -> GlobalAutonomyDefaults {
        if shouldFail { throw URLError(.cannotConnectToHost) }
        let clean = defaults.normalized()
        storedDefaults = clean
        updateHistory.append(clean)
        return clean
    }

    func fetchSessionAutonomyPolicy(sessionId: String, timeout: TimeInterval) async throws -> SessionAutonomyPolicyResponse {
        SessionAutonomyPolicyResponse(override: nil, effective: storedDefaults.resolve(override: nil, sessionId: sessionId))
    }
    func updateSessionAutonomyPolicy(_ policy: SessionAutonomyPolicy, timeout: TimeInterval) async throws -> SessionAutonomyPolicyResponse {
        SessionAutonomyPolicyResponse(override: policy, effective: storedDefaults.resolve(override: policy))
    }
    func deleteSessionAutonomyPolicy(sessionId: String, timeout: TimeInterval) async throws -> SessionAutonomyDeleteResponse {
        SessionAutonomyDeleteResponse(deleted: false, effective: storedDefaults.resolve(override: nil, sessionId: sessionId))
    }
    func listResumeTasks(sessionId: String?, status: TaskResumeStatus?, activeOnly: Bool, timeout: TimeInterval) async throws -> [ScheduledResumeTask] { [] }
    func recordQuotaExhausted(_ report: QuotaExhaustedReportRequest, timeout: TimeInterval) async throws -> ResumeTaskActionResponse { throw URLError(.unsupportedURL) }
    func triggerResumeTaskNow(id: String, timeout: TimeInterval) async throws -> ResumeTaskActionResponse { throw URLError(.unsupportedURL) }
    func switchResumeTaskEngineNow(id: String, targetEngine: String, timeout: TimeInterval) async throws -> ResumeTaskActionResponse { throw URLError(.unsupportedURL) }
    func cancelResumeTask(id: String, timeout: TimeInterval) async throws -> ScheduledResumeTask { throw URLError(.unsupportedURL) }
    func completeResumeTask(id: String, summary: TaskCompletionSummary, timeout: TimeInterval) async throws -> ScheduledResumeTask { throw URLError(.unsupportedURL) }
}

@MainActor
final class AutonomySettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "airtty.autonomy.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testGlobalSettingsPageAutonomyMetadataAndWindowTitle() {
        XCTAssertTrue(GlobalSettingsPage.allCases.contains(.autonomy))
        XCTAssertEqual(GlobalSettingsPage.autonomy.rawValue, "AI 与续跑")
        XCTAssertEqual(GlobalSettingsPage.autonomy.pageTitle, "AI 与续跑")
        XCTAssertEqual(GlobalSettingsPage(rawValue: "AI 与续跑"), .autonomy)
        XCTAssertFalse(GlobalSettingsPage.autonomy.pageSubtitle.isEmpty)
        XCTAssertFalse(GlobalSettingsPage.autonomy.badgeText.isEmpty)

        let title = SettingsView.windowTitle(for: .global, globalPage: .autonomy)
        XCTAssertTrue(title.contains(AppLanguageStore.shared.tr("AI 与续跑")), "Expected window title to reflect autonomy pane, got: \(title)")
    }

    func testLocalPersistenceDefaultsNormalizationAndCorruptFallback() {
        XCTAssertEqual(AutonomyDefaultsStore.defaultsKey, "airtty.autonomy.defaults.v1")
        let initial = AutonomyDefaultsStore.loadLocal(from: defaults)
        XCTAssertEqual(initial.approvalMode, .balanced)
        XCTAssertEqual(initial.quotaStrategy, .sameEngineResume)
        XCTAssertEqual(initial.defaultEngine, "auto")
        XCTAssertEqual(initial.fallbackOrder, ["claude", "codex", "gemini"])
        XCTAssertEqual(initial.maxAutoRetries, 5)
        XCTAssertEqual(initial.fallbackBackoffSec, 900)

        // Corrupt JSON falls back safely to locked defaults.
        defaults.set(Data("{not-json".utf8), forKey: AutonomyDefaultsStore.defaultsKey)
        XCTAssertEqual(AutonomyDefaultsStore.loadLocal(from: defaults), .lockedDefault)

        // Out-of-range fields and partial fallback orders normalize cleanly.
        let messy = GlobalAutonomyDefaults(
            approvalMode: .autonomous,
            quotaStrategy: .failoverChain,
            defaultEngine: "unknown-engine",
            fallbackOrder: ["GEMINI", "gemini", "bogus"],
            maxAutoRetries: 99,
            fallbackBackoffSec: 5
        )
        AutonomyDefaultsStore.saveLocal(messy, to: defaults)
        let loaded = AutonomyDefaultsStore.loadLocal(from: defaults)
        XCTAssertEqual(loaded.approvalMode, .autonomous)
        XCTAssertEqual(loaded.quotaStrategy, .failoverChain)
        XCTAssertEqual(loaded.defaultEngine, "auto")
        XCTAssertEqual(loaded.fallbackOrder, ["gemini", "claude", "codex"])
        XCTAssertEqual(loaded.maxAutoRetries, 20)
        XCTAssertEqual(loaded.fallbackBackoffSec, 30)
    }

    func testFallbackOrderReorderingAndBackoffMinuteClamping() {
        let base = ["claude", "codex", "gemini"]
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 0, delta: -1), base)
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 2, delta: 1), base)
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 0, delta: 1), ["codex", "claude", "gemini"])
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 2, delta: -1), ["claude", "gemini", "codex"])
        XCTAssertEqual(AutonomyDefaultsStore.normalizedFallbackOrder(["codex"]), ["codex", "claude", "gemini"])

        XCTAssertEqual(AutonomyDefaultsStore.backoffMinutes(from: 30), 1)
        XCTAssertEqual(AutonomyDefaultsStore.backoffMinutes(from: 900), 15)
        XCTAssertEqual(AutonomyDefaultsStore.backoffMinutes(from: 86_400), 1440)
        XCTAssertEqual(AutonomyDefaultsStore.backoffMinutes(from: 999_999), 1440)
        XCTAssertEqual(AutonomyDefaultsStore.backoffSeconds(from: 0), 60)
        XCTAssertEqual(AutonomyDefaultsStore.backoffSeconds(from: 15), 900)
        XCTAssertEqual(AutonomyDefaultsStore.backoffSeconds(from: 5000), 86_400)
    }

    func testDaemonSyncPullsCanonicalDefaultsWhenOnline() async {
        let remote = GlobalAutonomyDefaults(
            approvalMode: .autonomous,
            quotaStrategy: .failoverChain,
            defaultEngine: "codex",
            fallbackOrder: ["codex", "gemini", "claude"],
            maxAutoRetries: 8,
            fallbackBackoffSec: 1800
        )
        let mock = MockAutonomyIPCClient(defaults: remote)
        let store = AutonomyDefaultsStore(storage: defaults, ipcClient: mock, quotaLoader: { _ in [] })

        await store.syncWithDaemon(forceQuotaRefresh: false)

        XCTAssertEqual(store.defaults, remote)
        XCTAssertEqual(AutonomyDefaultsStore.loadLocal(from: defaults), remote)
        XCTAssertFalse(store.hasPendingLocalSync)
        if case .synced = store.syncState {} else { XCTFail("Expected .synced, got \(store.syncState)") }
        let counts = await mock.snapshotCounts()
        XCTAssertEqual(counts.fetches, 1)
        XCTAssertTrue(counts.updates.isEmpty)
    }

    func testOfflineEditPersistsLocallyAndReplaysPutOnReconnect() async {
        let mock = MockAutonomyIPCClient(defaults: .lockedDefault, shouldFail: true)
        let store = AutonomyDefaultsStore(storage: defaults, ipcClient: mock, quotaLoader: { _ in [] })

        store.apply {
            $0.approvalMode = .strict
            $0.quotaStrategy = .manual
            $0.defaultEngine = "gemini"
            $0.maxAutoRetries = 12
            $0.fallbackBackoffSec = 2400
        }
        await store.pushDefaults(store.defaults, generation: 1)

        XCTAssertTrue(store.hasPendingLocalSync)
        if case .offline = store.syncState {} else { XCTFail("Expected .offline, got \(store.syncState)") }
        XCTAssertEqual(AutonomyDefaultsStore.loadLocal(from: defaults).approvalMode, .strict)

        // Reopen Settings after daemon becomes reachable -> replays PUT rather than overwriting with stale GET.
        await mock.setShouldFail(false)
        let reopened = AutonomyDefaultsStore(storage: defaults, ipcClient: mock, quotaLoader: { _ in [] })
        XCTAssertTrue(reopened.hasPendingLocalSync)
        await reopened.syncWithDaemon(forceQuotaRefresh: false)

        XCTAssertFalse(reopened.hasPendingLocalSync)
        XCTAssertEqual(reopened.defaults.approvalMode, .strict)
        XCTAssertEqual(reopened.defaults.quotaStrategy, .manual)
        XCTAssertEqual(reopened.defaults.maxAutoRetries, 12)
        if case .synced = reopened.syncState {} else { XCTFail("Expected .synced, got \(reopened.syncState)") }
        let counts = await mock.snapshotCounts()
        XCTAssertEqual(counts.fetches, 0)
        XCTAssertEqual(counts.updates.last?.approvalMode, .strict)
    }

    func testStaleInFlightFetchDoesNotOverwriteNewerLocalEdit() async {
        let staleRemote = GlobalAutonomyDefaults(approvalMode: .strict, quotaStrategy: .manual)
        let mock = MockAutonomyIPCClient(defaults: staleRemote)
        await mock.armFetchGate()
        let store = AutonomyDefaultsStore(storage: defaults, ipcClient: mock, quotaLoader: { _ in [] })

        let fetchTask = Task { await store.syncWithDaemon(forceQuotaRefresh: false) }
        await mock.waitUntilFetchEntered()

        store.apply { $0.approvalMode = .autonomous }
        await mock.releaseFetchGate()
        await fetchTask.value
        await store.pushDefaults(store.defaults, generation: 1)

        XCTAssertEqual(store.defaults.approvalMode, .autonomous)
        XCTAssertEqual(AutonomyDefaultsStore.loadLocal(from: defaults).approvalMode, .autonomous)
    }

    func testClaudeSnippetValidJSONAndSetupCommandShellSafe() throws {
        let data = Data(AutonomyDefaultsStore.claudeStatusLineSnippet.utf8)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNotNil(parsed?["statusLine"])
        XCTAssertNotNil(parsed?["hooks"])
        XCTAssertTrue(AutonomyDefaultsStore.claudeStatusLineSnippet.contains("airtty-hook-bridge --adapter claude --event PreToolUse"))

        let trickySocket = "/tmp/o'brien/$(id)/control.sock"
        let cmd = AutonomyDefaultsStore.claudeSetupCommand(socketPath: trickySocket)
        XCTAssertTrue(cmd.contains("/v1/agent/quotas/report"))
        XCTAssertTrue(cmd.contains("claude_hook"))
        XCTAssertTrue(cmd.contains("cli_status_line"))
        XCTAssertTrue(cmd.contains("[ -n \"$SOCK\" ] || SOCK='/tmp/o'\\''brien/$(id)/control.sock'"))
        XCTAssertFalse(cmd.contains("${AIRTTY_CONTROL_SOCKET:-/tmp/"))

        // Rejects newlines/NULs by falling back to defaultSocketPath.
        let injected = AutonomyDefaultsStore.claudeSetupCommand(socketPath: "/tmp/a\nAIRTTY_EOF\nrm -rf /")
        XCTAssertFalse(injected.contains("rm -rf /"))

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let store = AutonomyDefaultsStore(storage: defaults)
        store.copyClaudeSetupCommand(socketPath: "/tmp/airtty.sock", pasteboard: pb)
        XCTAssertTrue(store.copiedSetupCommand)
        XCTAssertTrue((pb.string(forType: .string) ?? "").contains("SOCK='/tmp/airtty.sock'"))
    }

    func testQuotaOverviewEmptyWithoutRealDataAndPopulatesDualWindowSnapshots() async {
        let emptyStore = AutonomyDefaultsStore(storage: defaults, quotaLoader: { _ in [] })
        await emptyStore.refreshQuotas(force: true)
        XCTAssertTrue(emptyStore.quotas.isEmpty)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sample = AgentQuotaSnapshot(
            agentKind: .claude,
            updatedAtUnixMs: nowMs,
            fiveHour: AgentQuotaWindow.fromUsedPercent(38, windowMinutes: 300, resetAtUnixMs: nowMs + 3_600_000),
            weekly: AgentQuotaWindow.fromUsedPercent(22, windowMinutes: 10_080, resetAtUnixMs: nowMs + 86_400_000),
            source: .cliStatusLine,
            nodeID: "local"
        )
        let loadedStore = AutonomyDefaultsStore(storage: defaults, quotaLoader: { _ in [sample] })
        await loadedStore.refreshQuotas(force: true)
        XCTAssertEqual(loadedStore.quotas.count, 1)
        XCTAssertEqual(loadedStore.quotas[0].fiveHour?.remainingPercent, 62)
        XCTAssertEqual(loadedStore.quotas[0].weekly?.remainingPercent, 78)

        // Demo mode skips IPC & quota loaders cleanly.
        let mock = MockAutonomyIPCClient()
        let demoStore = AutonomyDefaultsStore(storage: defaults, ipcClient: mock, quotaLoader: { _ in [sample] }, isDemo: true)
        await demoStore.syncWithDaemon(forceQuotaRefresh: true)
        XCTAssertEqual(demoStore.syncState, .demo)
        XCTAssertTrue(demoStore.quotas.isEmpty)
        let counts = await mock.snapshotCounts()
        XCTAssertEqual(counts.fetches, 0)
    }

    func testDockTableHeaderAndAutonomyViewRespectTenPointFontFloor() throws {
        let host = NSHostingView(rootView: DockTableHeader(columns: .expanded, showsSelection: true).frame(width: 260))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(host.fittingSize.height, 10)
        XCTAssertLessThanOrEqual(host.fittingSize.width, 260)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let files = [
            "macOS/MonitorPanels/Dock/DockTableHeader.swift",
            "macOS/Settings/General/AutonomyAndQuotaSettingsView.swift"
        ]
        let regex = try NSRegularExpression(pattern: #"\.system\(\s*size:\s*([0-9]+(?:\.[0-9]+)?)"#)
        for rel in files {
            let text = try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range(at: 1), in: text), let size = Double(text[r]) {
                    XCTAssertGreaterThanOrEqual(size, 10.0, "Sub-10pt font (\(size)pt) found in \(rel)")
                }
            }
        }
    }
}
