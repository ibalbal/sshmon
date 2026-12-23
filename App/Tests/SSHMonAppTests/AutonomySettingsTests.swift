import AppKit
import Darwin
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
        XCTAssertEqual(initial.fallbackOrder, ["claude", "codex", "gemini", "agy", "opencode"])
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
        XCTAssertEqual(loaded.fallbackOrder, ["gemini", "claude", "codex", "agy", "opencode"])
        XCTAssertEqual(loaded.maxAutoRetries, 20)
        XCTAssertEqual(loaded.fallbackBackoffSec, 30)
    }

    func testFallbackOrderReorderingAndBackoffMinuteClamping() {
        let base = ["claude", "codex", "gemini", "agy", "opencode"]
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 0, delta: -1), base)
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 4, delta: 1), base)
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 0, delta: 1), ["codex", "claude", "gemini", "agy", "opencode"])
        XCTAssertEqual(AutonomyDefaultsStore.moveFallbackEngine(in: base, at: 4, delta: -1), ["claude", "codex", "gemini", "opencode", "agy"])
        XCTAssertEqual(AutonomyDefaultsStore.normalizedFallbackOrder(["codex"]), ["codex", "claude", "gemini", "agy", "opencode"])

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
            fallbackOrder: ["codex", "gemini", "claude", "agy", "opencode"],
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
        let expectedProtocolVersion = AirTTYProtocolHandshake.local.protocolVersion
        XCTAssertTrue(cmd.contains("/v1/agent/quotas/report"))
        XCTAssertTrue(cmd.contains("claude_hook"))
        XCTAssertTrue(cmd.contains("cli_status_line"))
        XCTAssertTrue(cmd.contains("-H 'AirTTY-Protocol: \(expectedProtocolVersion)'"))
        let headerRegex = try NSRegularExpression(pattern: #"-H 'AirTTY-Protocol: ([^']+)'"#)
        let headerMatches = headerRegex.matches(in: cmd, range: NSRange(cmd.startIndex..., in: cmd))
        XCTAssertEqual(headerMatches.count, 1)
        let versionRange = try XCTUnwrap(Range(headerMatches[0].range(at: 1), in: cmd))
        XCTAssertEqual(String(cmd[versionRange]), expectedProtocolVersion)
        XCTAssertTrue(cmd.contains("[ -n \"$SOCK\" ] || SOCK='/tmp/o'\\''brien/$(id)/control.sock'"))
        XCTAssertFalse(cmd.contains("${AIRTTY_CONTROL_SOCKET:-/tmp/"))

        // Rejects newlines/NULs by falling back to the default control socket (AirTTYDataPaths).
        let injected = AutonomyDefaultsStore.claudeSetupCommand(socketPath: "/tmp/a\nAIRTTY_EOF\nrm -rf /")
        XCTAssertFalse(injected.contains("rm -rf /"))

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let store = AutonomyDefaultsStore(storage: defaults)
        store.copyClaudeSetupCommand(socketPath: "/tmp/airtty.sock", pasteboard: pb)
        XCTAssertTrue(store.copiedSetupCommand)
        XCTAssertTrue((pb.string(forType: .string) ?? "").contains("SOCK='/tmp/airtty.sock'"))
    }

    func testClaudeQuotaHookRealUnixSocketEnforcesProtocolHeader() throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let candidateBase = FileManager.default.temporaryDirectory
        let baseDir = (candidateBase.path.utf8.count + 20 < 100)
            ? candidateBase
            : URL(fileURLWithPath: "/tmp", isDirectory: true)
        let tempDir = baseDir.appendingPathComponent("aq-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {
                XCTFail("Failed to remove temporary directory \(tempDir.path): \(error)")
            }
        }

        let sockPath = tempDir.appendingPathComponent("c.sock").path
        let server = try QuotaHookMockUnixServer(socketPath: sockPath)
        defer { server.stop() }

        let localVersion = AirTTYProtocolHandshake.local.protocolVersion
        let localMajor = try XCTUnwrap(Int(localVersion.split(separator: ".").first ?? ""))
        let incompatibleVersion = "\(localMajor + 1).0"

        var baseEnv = ProcessInfo.processInfo.environment
        if (baseEnv["PATH"] ?? "").isEmpty {
            baseEnv["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        baseEnv.removeValue(forKey: "AIRTTY_CONTROL_SOCKET")

        let rawProbeBody = Data(#"{"format":"claude_hook","nodeId":"local","source":"cli_status_line","payload":{"rate_limits":{}}}"#.utf8)

        // 1. Missing AirTTY-Protocol header must be rejected with HTTP 412 upgradeRequired (target: app).
        let missingHeaderRes = try Self.runSubprocess(
            executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: [
                "-sS", "--max-time", "2",
                "--unix-socket", sockPath,
                "-H", "Content-Type: application/json",
                "--data-binary", "@-",
                "-w", "\n%{http_code}",
                "http://localhost/v1/agent/quotas/report"
            ],
            environment: baseEnv,
            stdinData: rawProbeBody
        )
        XCTAssertEqual(missingHeaderRes.status, 0, "curl failed: \(String(decoding: missingHeaderRes.stderr, as: UTF8.self))")
        let (missingBody, missingCode) = try Self.splitCurlBodyAndStatus(missingHeaderRes.stdout)
        XCTAssertEqual(missingCode, 412)
        let missingError = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: missingBody)
        XCTAssertEqual(missingError.code, .upgradeRequired)
        XCTAssertEqual(missingError.upgrade?.target, .app)

        // 2. Wrong/incompatible AirTTY-Protocol header must be rejected with HTTP 412 upgradeRequired.
        let wrongHeaderRes = try Self.runSubprocess(
            executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: [
                "-sS", "--max-time", "2",
                "--unix-socket", sockPath,
                "-H", "Content-Type: application/json",
                "-H", "AirTTY-Protocol: \(incompatibleVersion)",
                "--data-binary", "@-",
                "-w", "\n%{http_code}",
                "http://localhost/v1/agent/quotas/report"
            ],
            environment: baseEnv,
            stdinData: rawProbeBody
        )
        XCTAssertEqual(wrongHeaderRes.status, 0, "curl failed: \(String(decoding: wrongHeaderRes.stderr, as: UTF8.self))")
        let (wrongBody, wrongCode) = try Self.splitCurlBodyAndStatus(wrongHeaderRes.stdout)
        XCTAssertEqual(wrongCode, 412)
        let wrongError = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: wrongBody)
        XCTAssertEqual(wrongError.code, .upgradeRequired)
        XCTAssertEqual(wrongError.upgrade?.requiredVersion, AirTTYProtocolHandshake.local.minProtocolVersion)

        XCTAssertEqual(server.snapshotRequests().filter { $0.statusCode == 200 }.count, 0)

        // 3. Execute the actual generated setup command in an isolated HOME, then run the generated hook script.
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var hookEnv = baseEnv
        hookEnv["HOME"] = fakeHome.path

        let setupCmd = AutonomyDefaultsStore.claudeSetupCommand(socketPath: sockPath)
        let setupRes = try Self.runSubprocess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", setupCmd],
            environment: hookEnv
        )
        XCTAssertEqual(
            setupRes.status, 0,
            "Setup command failed: \(String(decoding: setupRes.stderr, as: UTF8.self))"
        )

        let hookURL = fakeHome.appendingPathComponent(".config/airtty/claude-quota-hook.sh")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: hookURL.path))
        let settingsURL = fakeHome.appendingPathComponent(".claude/settings.json")
        let settingsJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        let statusLine = settingsJSON?["statusLine"] as? [String: Any]
        XCTAssertEqual(statusLine?["command"] as? String, "$HOME/.config/airtty/claude-quota-hook.sh")

        let sampleHookInput = Data(#"{"model":{"id":"claude-sonnet-4-5"},"rate_limits":{"five_hour":{"used_percentage":38},"seven_day":{"used_percentage":22}}}"#.utf8)
        let hookRes = try Self.runSubprocess(
            executableURL: hookURL,
            arguments: [],
            environment: hookEnv,
            stdinData: sampleHookInput
        )
        XCTAssertEqual(
            hookRes.status, 0,
            "Hook script failed: \(String(decoding: hookRes.stderr, as: UTF8.self))"
        )

        let requests = server.snapshotRequests()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].statusCode, 412)
        XCTAssertTrue(requests[0].protocolHeaders.isEmpty)
        XCTAssertEqual(requests[1].statusCode, 412)
        XCTAssertEqual(requests[1].protocolHeaders, [incompatibleVersion])

        let accepted = requests[2]
        XCTAssertEqual(accepted.statusCode, 200)
        XCTAssertEqual(accepted.method, "POST")
        XCTAssertEqual(accepted.path, "/v1/agent/quotas/report")
        XCTAssertEqual(accepted.contentType, "application/json")
        XCTAssertEqual(accepted.protocolHeaders, [localVersion])

        let decodedBody = try XCTUnwrap(try JSONSerialization.jsonObject(with: accepted.body) as? [String: Any])
        XCTAssertEqual(decodedBody["format"] as? String, "claude_hook")
        XCTAssertEqual(decodedBody["nodeId"] as? String, "local")
        XCTAssertEqual(decodedBody["source"] as? String, "cli_status_line")
        let payload = try XCTUnwrap(decodedBody["payload"] as? [String: Any])
        let rateLimits = try XCTUnwrap(payload["rate_limits"] as? [String: Any])
        XCTAssertEqual((rateLimits["five_hour"] as? [String: Any])?["used_percentage"] as? Int, 38)
        XCTAssertEqual((rateLimits["seven_day"] as? [String: Any])?["used_percentage"] as? Int, 22)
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
            "macOS/Settings/General/AutonomyAndQuotaSettingsView.swift",
            "macOS/Settings/General/DetectedAgentCLISectionView.swift",
            "macOS/Workbench/Quota/QuotaPopoverView.swift",
            "macOS/Workbench/Quota/QuotaPopoverCLIRow.swift",
            "macOS/Workbench/Quota/QuotaFooterSlotView.swift"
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

    func testLegacyThreeEngineJSONUpgradesToCanonicalFiveEngines() {
        let legacyJSON = """
        {
          "approvalMode": "balanced",
          "quotaStrategy": "failover_chain",
          "defaultEngine": "codex",
          "fallbackOrder": ["gemini", "codex", "claude"],
          "maxAutoRetries": 5,
          "fallbackBackoffSec": 900
        }
        """
        defaults.set(Data(legacyJSON.utf8), forKey: AutonomyDefaultsStore.defaultsKey)
        let upgraded = AutonomyDefaultsStore.loadLocal(from: defaults)
        XCTAssertEqual(upgraded.defaultEngine, "codex")
        XCTAssertEqual(upgraded.fallbackOrder, ["gemini", "codex", "claude", "agy", "opencode"])

        XCTAssertEqual(
            AutonomyDefaultsStore.selectablePrimaryEngines,
            ["auto", "claude", "codex", "gemini", "agy", "opencode"]
        )
        XCTAssertEqual(AutonomyDefaultsStore.engineDisplayName("agy"), "Antigravity (agy)")
        XCTAssertEqual(AutonomyDefaultsStore.engineDisplayName("opencode"), "OpenCode")
        XCTAssertEqual(AutonomyDefaultsStore.compactEngineName("agy"), "agy")
    }

    func testAutonomyStoreCLIDiscoveryCachingAndDemoFixtures() async {
        actor ProbeCounter {
            var count = 0
            func next() -> Int { count += 1; return count }
            func value() -> Int { count }
        }
        let counter = ProbeCounter()
        let store = AutonomyDefaultsStore(
            storage: defaults,
            cliDiscoveryLoader: {
                _ = await counter.next()
                return AgentCLICatalog.all.map { desc in
                    DetectedAgentCLI.from(
                        descriptor: desc,
                        nodeID: "local",
                        isInstalled: desc.engine == "claude" || desc.engine == "agy",
                        binaryPath: "/opt/homebrew/bin/\(desc.binaryName)",
                        version: "1.0.0",
                        hasConfigDir: true,
                        configPath: "~/\(desc.relativeConfigDir)",
                        probedAtUnixMs: 1_700_000_000_000
                    )
                }
            }
        )

        await store.refreshDetectedCLIs(force: false)
        await store.refreshDetectedCLIs(force: false)
        let afterCached = await counter.value()
        XCTAssertEqual(afterCached, 1)
        XCTAssertEqual(store.detectedCLIs.filter(\.isInstalled).map(\.engine), ["claude", "agy"])

        await store.refreshDetectedCLIs(force: true)
        let afterForced = await counter.value()
        XCTAssertEqual(afterForced, 2)

        let demoStore = AutonomyDefaultsStore(storage: defaults, isDemo: true)
        await demoStore.refreshDetectedCLIs(force: false)
        XCTAssertEqual(demoStore.detectedCLIs.count, 5)
        XCTAssertTrue(demoStore.detectedCLIs.allSatisfy(\.isInstalled))
    }

    func testQuotaCoordinatorFiveEngineDiscoveryTTLAndPriority() async {
        actor ProbeCounter {
            var count = 0
            func bump() { count += 1 }
            func value() -> Int { count }
        }
        let counter = ProbeCounter()
        let tempCodexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-empty-codex-\(UUID().uuidString)", isDirectory: true)
        let coordinator = WorkbenchQuotaCoordinator(
            isDemo: false,
            localCodexHomeURL: tempCodexHome,
            localCLIDiscoveryLoader: {
                await counter.bump()
                return AgentCLICatalog.all.map { desc in
                    let installed = desc.engine == "codex" || desc.engine == "agy" || desc.engine == "opencode"
                    return DetectedAgentCLI.from(
                        descriptor: desc,
                        nodeID: "local",
                        isInstalled: installed,
                        binaryPath: installed ? "/usr/local/bin/\(desc.binaryName)" : nil,
                        version: installed ? "2.0.1" : nil,
                        hasConfigDir: installed,
                        configPath: installed ? "~/\(desc.relativeConfigDir)" : nil,
                        probedAtUnixMs: 1_700_000_000_000
                    )
                }
            }
        )

        await coordinator.refreshLocalDetectedCLIs(force: false)
        await coordinator.refreshLocalDetectedCLIs(force: false)
        let countAfterTTL = await counter.value()
        XCTAssertEqual(countAfterTTL, 1, "Expected 120s TTL to deduplicate non-forced local CLI probe")
        XCTAssertEqual(coordinator.localDetectedCLIs.count, 5)
        XCTAssertEqual(coordinator.detectedCLIs(forNodeID: "local").count, 5)
        XCTAssertEqual(coordinator.installedEngines(forNodeID: "local"), ["codex", "agy", "opencode"])

        await coordinator.refresh(nodeID: "remote-node-1", force: true)
        let countAfterRemote = await counter.value()
        XCTAssertEqual(countAfterRemote, 1, "Remote node refresh must not force-reprobe local CLIs")

        await coordinator.refresh(nodeID: "local", force: true)
        let countAfterLocalForce = await counter.value()
        XCTAssertEqual(countAfterLocalForce, 2, "Local forced refresh should re-probe local CLIs")

        // Verify 5-engine snapshot ordering & primary selection includes agy and opencode.
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let agySnap = AgentQuotaSnapshot(
            agentKind: .agy,
            updatedAtUnixMs: nowMs,
            fiveHour: .fromRemainingPercent(75, windowMinutes: 300),
            source: .terminalUsage,
            nodeID: "local"
        )
        let opencodeSnap = AgentQuotaSnapshot(
            agentKind: .opencode,
            updatedAtUnixMs: nowMs,
            fiveHour: .fromRemainingPercent(90, windowMinutes: 300),
            source: .terminalUsage,
            nodeID: "local"
        )
        coordinator.merge(opencodeSnap)
        coordinator.merge(agySnap)
        XCTAssertEqual(coordinator.orderedSnapshots.map(\.agentKind), [.agy, .opencode])
        XCTAssertEqual(coordinator.primarySnapshot()?.agentKind, .agy)

        // Demo mode populates all 5 realistic detected CLIs.
        let demoCoordinator = WorkbenchQuotaCoordinator(isDemo: true)
        demoCoordinator.seedDemoSnapshots()
        XCTAssertEqual(demoCoordinator.localDetectedCLIs.count, 5)
        XCTAssertEqual(
            demoCoordinator.installedEngines(forNodeID: "local"),
            ["claude", "codex", "gemini", "agy", "opencode"]
        )

        // Footer formatting covers all 5 engines and calm zero-quota indicator.
        XCTAssertEqual(QuotaFooterFormatting.enginePopoverLabel(.agy), "Antigravity (agy)")
        XCTAssertEqual(QuotaFooterFormatting.enginePopoverLabel(.opencode), "OpenCode")
        XCTAssertEqual(QuotaFooterFormatting.engineShortInitial(.claude), "C")
        XCTAssertEqual(QuotaFooterFormatting.engineShortInitial(.codex), "X")
        XCTAssertEqual(QuotaFooterFormatting.engineShortInitial(.gemini), "G")
        XCTAssertEqual(QuotaFooterFormatting.engineShortInitial(.agy), "A")
        XCTAssertEqual(QuotaFooterFormatting.engineShortInitial(.opencode), "O")
        XCTAssertEqual(QuotaFooterFormatting.noQuotaIndicatorText(installedCount: 5), "AI 5 · 待采集")
        XCTAssertNil(QuotaFooterFormatting.noQuotaIndicatorText(installedCount: 0))
    }

    private struct CommandExecutionResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private static func splitCurlBodyAndStatus(_ output: Data) throws -> (body: Data, statusCode: Int) {
        let newline = Data("\n".utf8)
        guard let range = output.range(of: newline, options: .backwards) else {
            throw NSError(domain: "AutonomySettingsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing HTTP status trailer from curl"])
        }
        let body = Data(output[..<range.lowerBound])
        let statusText = String(decoding: output[range.upperBound...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let code = Int(statusText) else {
            throw NSError(domain: "AutonomySettingsTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unparseable curl status code: \(statusText)"])
        }
        return (body, code)
    }

    private static func runSubprocess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        stdinData: Data? = nil
    ) throws -> CommandExecutionResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        var stdinPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        }

        try process.run()

        if let stdinData, let stdinPipe {
            try stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
            try stdinPipe.fileHandleForWriting.close()
        }

        let group = DispatchGroup()
        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let outHandle = SendableFileHandle(stdoutPipe.fileHandleForReading)
        let errHandle = SendableFileHandle(stderrPipe.fileHandleForReading)

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outHandle.handle.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errHandle.handle.readDataToEndOfFile())
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        return CommandExecutionResult(
            status: process.terminationStatus,
            stdout: outBox.get(),
            stderr: errBox.get()
        )
    }
}

private final class SendableFileHandle: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

private struct RecordedControlRequest: Sendable {
    let method: String
    let path: String
    let contentType: String?
    let protocolHeaders: [String]
    let body: Data
    let statusCode: Int
}

private final class QuotaHookMockUnixServer: @unchecked Sendable {
    private static let instanceID = "autonomy-quota-hook-fixture"
    private let lock = NSLock()
    private var recorded: [RecordedControlRequest] = []
    private let listenFD: Int32
    private let wakeReadFD: Int32
    private let wakeWriteFD: Int32
    private let stopped = DispatchSemaphore(value: 0)
    private var didStop = false
    let socketPath: String

    init(socketPath: String) throws {
        self.socketPath = socketPath

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { destination in
            destination.copyBytes(from: pathBytes)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        _ = fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)

        Darwin.unlink(socketPath)
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            Darwin.close(pipeFDs[0])
            Darwin.close(pipeFDs[1])
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        guard Darwin.chmod(socketPath, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            Darwin.close(pipeFDs[0])
            Darwin.close(pipeFDs[1])
            Darwin.unlink(socketPath)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        self.listenFD = fd
        self.wakeReadFD = pipeFDs[0]
        self.wakeWriteFD = pipeFDs[1]

        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            ready.signal()
            self.acceptLoop()
        }
        ready.wait()
    }

    func snapshotRequests() -> [RecordedControlRequest] {
        lock.withLock { recorded }
    }

    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            if didStop { return false }
            didStop = true
            return true
        }
        guard shouldStop else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(wakeWriteFD, &byte, 1)
        Darwin.close(wakeWriteFD)
        stopped.wait()
        Darwin.unlink(socketPath)
    }

    private func acceptLoop() {
        defer {
            Darwin.close(listenFD)
            Darwin.close(wakeReadFD)
            stopped.signal()
        }
        var pollFDs = [
            pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0)
        ]
        while true {
            pollFDs[0].revents = 0
            pollFDs[1].revents = 0
            let rc = Darwin.poll(&pollFDs, nfds_t(pollFDs.count), -1)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pollFDs[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (pollFDs[0].revents & Int16(POLLIN)) != 0 {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                serve(clientFD)
                Darwin.close(clientFD)
            }
        }
    }

    private func serve(_ fd: Int32) {
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        while raw.range(of: sep) == nil {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
        }
        guard let sepRange = raw.range(of: sep) else { return }

        let headerLines = String(decoding: raw[..<sepRange.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestParts = (headerLines.first ?? "").split(separator: " ")
        guard requestParts.count >= 2 else { return }
        let method = String(requestParts[0])
        let path = String(requestParts[1])

        var protocolHeaders: [String] = []
        var contentType: String?
        var contentLength: Int?
        var isChunked = false
        var expectsContinue = false

        for line in headerLines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "airtty-protocol":
                protocolHeaders.append(value)
            case "content-type":
                contentType = value
            case "content-length":
                contentLength = Int(value)
            case "transfer-encoding":
                if value.lowercased().contains("chunked") { isChunked = true }
            case "expect":
                if value.lowercased() == "100-continue" { expectsContinue = true }
            default:
                break
            }
        }

        if expectsContinue {
            sendAll(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), to: fd)
        }

        let body: Data
        if let contentLength {
            let expectedTotal = sepRange.upperBound + contentLength
            while raw.count < expectedTotal {
                let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
            }
            let endIndex = min(raw.count, expectedTotal)
            body = Data(raw[sepRange.upperBound..<endIndex])
        } else if isChunked {
            body = readChunkedBody(fd: fd, initial: Data(raw[sepRange.upperBound...]))
        } else {
            body = Data(raw[sepRange.upperBound...])
        }

        let (statusCode, statusText, payload) = evaluateResponse(protocolHeaders: protocolHeaders)
        lock.withLock {
            recorded.append(RecordedControlRequest(
                method: method,
                path: path,
                contentType: contentType,
                protocolHeaders: protocolHeaders,
                body: body,
                statusCode: statusCode
            ))
        }

        let responseHeader = "HTTP/1.1 \(statusCode) \(statusText)\r\nAirTTY-Instance: \(Self.instanceID)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        sendAll(Data(responseHeader.utf8) + payload, to: fd)
    }

    private func evaluateResponse(protocolHeaders: [String]) -> (Int, String, Data) {
        let local = AirTTYProtocolHandshake.local
        if protocolHeaders.isEmpty {
            return (412, "Precondition Failed", encodeUpgradeError(target: .app, requiredVersion: local.minProtocolVersion))
        }
        guard protocolHeaders.count == 1 else {
            let malformed = Data(#"{"code":"invalidRequest","message":"expected one AirTTY-Protocol version","retryable":false,"stage":"channel","reason":"malformedProtocolHeader"}"#.utf8)
            return (400, "Bad Request", malformed)
        }
        let offeredVersion = protocolHeaders[0]
        var remote = local
        remote.protocolVersion = offeredVersion
        remote.minProtocolVersion = local.minProtocolVersion
        if local.evaluate(remote) == .upgradeRequired {
            return (412, "Precondition Failed", encodeUpgradeError(target: .app, requiredVersion: local.minProtocolVersion))
        }
        return (200, "OK", Data(#"{"ok":true}"#.utf8))
    }

    private func encodeUpgradeError(target: AirTTYUpgrade.Target, requiredVersion: String) -> Data {
        let error = AirTTYConnError(
            code: .upgradeRequired,
            message: "control protocol upgrade required",
            stage: .channel,
            upgrade: AirTTYUpgrade(target: target, requiredVersion: requiredVersion)
        )
        do {
            return try AirTTYConnectionJSON.makeEncoder().encode(error)
        } catch {
            XCTFail("Failed to encode AirTTYConnError: \(error)")
            return Data()
        }
    }

    private func readChunkedBody(fd: Int32, initial: Data) -> Data {
        var buffer = Data()
        buffer.append(contentsOf: initial)
        var decoded = Data()
        var readBuf = [UInt8](repeating: 0, count: 4096)
        let crlf = Data("\r\n".utf8)

        func fillMore() -> Bool {
            while true {
                let n = readBuf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                buffer.append(contentsOf: readBuf[0..<n])
                return true
            }
        }

        while true {
            while buffer.range(of: crlf) == nil {
                if !fillMore() { return decoded }
            }
            guard let lineEnd = buffer.range(of: crlf) else { return decoded }
            let sizeLine = String(decoding: buffer[buffer.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            buffer.removeSubrange(buffer.startIndex..<lineEnd.upperBound)
            guard let chunkSize = Int(sizeLine, radix: 16) else { return decoded }
            if chunkSize == 0 { return decoded }
            while buffer.count < chunkSize + 2 {
                if !fillMore() { return decoded }
            }
            decoded.append(buffer.prefix(chunkSize))
            buffer.removeFirst(chunkSize + 2)
        }
    }

    private func sendAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.send(fd, base.advanced(by: offset), rawBuf.count - offset, 0)
                if written < 0 && errno == EINTR { continue }
                if written <= 0 { break }
                offset += written
            }
        }
    }
}
