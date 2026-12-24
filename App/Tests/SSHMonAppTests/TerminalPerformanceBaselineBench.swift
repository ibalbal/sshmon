import SSHMonTestSupport
import AppKit
import CryptoKit
import Darwin
import Foundation
import Metal
import QuartzCore
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
import SSHMonShared
@testable import SSHMonSSHMac
@testable import SwiftTerm

/// Opt-in terminal performance baseline harness invoked by `scripts/bench/terminal-bench.sh`.
/// Inactive during normal `./scripts/test-all.sh` runs (`AIRTTY_RUN_TERMINAL_BENCH != "1"`).
/// Uses zero `XCTSkip` calls so normal CI stays clean with no extra skipped tests.
final class TerminalPerformanceBaselineBench: XCTestCase {
    @MainActor private lazy var connectionService = ConnectionClient(transport: UnixSocketTransport(socketPath: AirTTYDataPaths.current().controlSocketPath, stateDirectory: AirTTYDataPaths.current().stateDirectory.path))

    @MainActor
    func testRunTerminalPerformanceBaselineWhenRequested() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AIRTTY_RUN_TERMINAL_BENCH"] == "1" else { return }

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let mode = (env["AIRTTY_BENCH_MODE"] ?? "all").lowercased()
        let outJSONPath = env["AIRTTY_BENCH_OUTPUT_JSON"] ?? "/tmp/airtty-terminal-bench.json"
        let payload50Path = try XCTUnwrap(env["AIRTTY_BENCH_PAYLOAD_50MB"], "Missing AIRTTY_BENCH_PAYLOAD_50MB")
        let sshPayload50Path = env["AIRTTY_BENCH_SSH_PAYLOAD_50MB"] ?? payload50Path
        let scrollLines = Int(env["AIRTTY_BENCH_SCROLL_LINES"] ?? "") ?? 100_000
        let scrollSeconds = Double(env["AIRTTY_BENCH_SCROLL_SECONDS"] ?? "") ?? 10.0
        let concurrentCount = Int(env["AIRTTY_BENCH_CONCURRENT_SESSIONS"] ?? "") ?? 5
        let concurrentSeconds = Double(env["AIRTTY_BENCH_CONCURRENT_SECONDS"] ?? "") ?? 10.0
        let streamLinesPerSec = Int(env["AIRTTY_BENCH_STREAM_LINES_PER_SEC"] ?? "") ?? 2_000

        let runLocal = mode == "all" || mode == "local"
        let runSSH = mode == "all" || mode == "ssh"

        let targetFallbackFPS = Int(env["AIRTTY_BENCH_TARGET_FPS"] ?? "") ?? 120
        var results: [String: BenchModeResult] = [:]
        var notes: [String] = []
        var usedTimerFallback = false
        var effectiveTargetFPS = max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)

        if runLocal {
            #if SSHMON_MAS
            notes.append("local mode skipped: MAS sandbox build does not allow local daemon PTY")
            #else
            let (localRes, localFallback, localFPS) = try await runSuite(
                kind: .local,
                payloadPath: payload50Path,
                scrollLines: scrollLines,
                scrollSeconds: scrollSeconds,
                concurrentCount: concurrentCount,
                concurrentSeconds: concurrentSeconds,
                streamLinesPerSec: streamLinesPerSec,
                fallbackFPS: targetFallbackFPS
            )
            results["local"] = localRes
            usedTimerFallback = usedTimerFallback || localFallback
            effectiveTargetFPS = localFPS
            #endif
        }

        if runSSH {
            let host = env["AIRTTY_BENCH_SSH_HOST"] ?? "127.0.0.1"
            let port = Int(env["AIRTTY_BENCH_SSH_PORT"] ?? "") ?? 22
            let user = env["AIRTTY_BENCH_SSH_USER"] ?? NSUserName()
            let keyPath = env["AIRTTY_BENCH_SSH_KEY"] ?? ""
            let hostKeyPub = env["AIRTTY_BENCH_SSH_HOSTKEY_PUB"] ?? ""
            let engineRaw = (env["AIRTTY_BENCH_SSH_ENGINE"] ?? "native").lowercased()
            let enginePreference: AirTTYEnginePreference = engineRaw == "openssh" ? .openssh : .sshcore

            let server = ServerDefinition(
                name: "bench-\(host)",
                host: host,
                port: port,
                username: user,
                authentication: keyPath.isEmpty ? .agent : .privateKey,
                privateKeyPath: keyPath,
                usesSSHConfig: keyPath.isEmpty,
                connectionTimeoutSeconds: 15,
                enginePreference: enginePreference
            )
            if !hostKeyPub.isEmpty {
                try await trustBenchmarkHost(server, publicKeyPath: hostKeyPub)
            }
            let (sshRes, sshFallback, sshFPS) = try await runSuite(
                kind: .ssh(server: server, engineLabel: enginePreference.rawValue),
                payloadPath: sshPayload50Path,
                scrollLines: scrollLines,
                scrollSeconds: scrollSeconds,
                concurrentCount: concurrentCount,
                concurrentSeconds: concurrentSeconds,
                streamLinesPerSec: streamLinesPerSec,
                fallbackFPS: targetFallbackFPS
            )
            results["ssh"] = sshRes
            usedTimerFallback = usedTimerFallback || sshFallback
            effectiveTargetFPS = sshFPS
        }

        let payloadBytes = (try? FileManager.default.attributesOfItem(atPath: payload50Path)[.size] as? Int64) ?? 0
        let hasLiveDisplay = !usedTimerFallback
        let screenScale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        let displayMode = hasLiveDisplay
            ? "live display TerminalWindowRenderThread (\(effectiveTargetFPS) Hz)"
            : "non-ticking/headless display -> \(effectiveTargetFPS) Hz DispatchSourceTimer + MacTerminalSurfaceView"
        let report = BenchReport(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            pid: ProcessInfo.processInfo.processIdentifier,
            hasLiveDisplay: hasLiveDisplay,
            displayMode: displayMode,
            screenMaxFPS: effectiveTargetFPS,
            screenBackingScale: screenScale,
            metalHardwareSupported: MTLCreateSystemDefaultDevice() != nil,
            payloadBytes: payloadBytes,
            scrollLinesTarget: scrollLines,
            scrollSecondsTarget: scrollSeconds,
            concurrentSessionsTarget: concurrentCount,
            concurrentSecondsTarget: concurrentSeconds,
            streamLinesPerSecPerSession: streamLinesPerSec,
            modes: results,
            notes: notes
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        let outURL = URL(fileURLWithPath: outJSONPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: outURL, options: .atomic)
        print("[AIRTTY-BENCH] Wrote JSON results to \(outJSONPath)")
    }

    // MARK: - Suite Runner

    enum SessionKind {
        case local
        case ssh(server: ServerDefinition, engineLabel: String)

        var label: String {
            switch self {
            case .local: return "local"
            case .ssh(_, let engine): return "ssh(\(engine))"
            }
        }
    }

    @MainActor
    final class ManagedBenchSession {
        let terminal: SSHShellView
        let surfaceView: MacTerminalSurfaceView
        let appearanceStore: TerminalAppearanceStore
        let localSession: LocalPTYSession?
        let sshSession: SSHTerminalSession?

        init(local: LocalPTYSession) {
            self.localSession = local
            self.sshSession = nil
            self.terminal = local.terminal
            self.surfaceView = local.surfaceView
            self.appearanceStore = local.appearanceStore
        }

        init(ssh: SSHTerminalSession) {
            self.localSession = nil
            self.sshSession = ssh
            self.terminal = ssh.terminal
            self.surfaceView = ssh.surfaceView
            self.appearanceStore = ssh.appearanceStore
        }

        var core: TerminalSessionCore? {
            localSession?.core ?? sshSession?.core
        }

        func presentedFrameCount() -> Int {
            Int(surfaceView.renderDiagnostics.presentedFrames)
        }

        func sendCommand(_ command: String) {
            core?.send(.text(command + "\n"))
        }

        func sendInterrupt() {
            core?.send(.bytes(Data([0x03])))
        }

        func tailText(_ core: TerminalSessionCore, maxLines: Int) async -> String {
            await core.waitUntilParserIdle()
            let bottom = core.state.scroll.bottomLine + max(1, terminal.currentLayout.rows)
            let start = max(0, bottom - maxLines)
            return await core.screenText(
                range: TerminalTextRange(startRow: start, startCol: 0, endRow: bottom, endCol: Int.max)
            )
        }

        func stop() {
            if let localSession {
                Task { @MainActor in await localSession.detach() }
            }
            sshSession?.stop()
            appearanceStore.scrollbackLines = 1_000
            terminal.removeFromSuperview()
        }
    }

    @MainActor
    func openSession(kind: SessionKind, frame: NSRect, scrollback: Int) async throws -> ManagedBenchSession {
        let store = makeTestAppearanceStore()
        store.scrollbackLines = scrollback
        switch kind {
        case .local:
            let req = WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "/tmp",
                preset: .custom,
                customCommand: "env PS1='' /bin/sh"
            )
            let cpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-bench-cp-\(UUID().uuidString)", isDirectory: true)
            #if SSHMON_MAS
            let launcher: any AirTTYLocalPTYLaunching = AirTTYUnsupportedLocalPTYLauncher()
            #else
            let paths = AirTTYDataPaths.current()
            let launcher: any AirTTYLocalPTYLaunching = AirTTYLocalPTYClient(
                socketPath: paths.controlSocketPath,
                stateDirectory: paths.stateDirectory.path
            )
            #endif
            let session = LocalPTYSession(
                request: req,
                isDemo: false,
                isDark: true,
                defaults: .init(),
                appearanceStore: store,
                connectionService: connectionService,
                localPTYLauncher: launcher,
                checkpoints: TerminalCheckpointStore(directory: cpDir)
            )
            session.terminal.frame = frame
            session.start()
            return ManagedBenchSession(local: session)

        case .ssh(let server, _):
            let session = SSHTerminalSession(
                server: server,
                isDemo: false,
                useSavedCredentials: { false },
                connectionService: connectionService,
                appearanceStore: store
            )
            session.shellIntegrationAutoInject = false
            session.terminal.frame = frame
            return ManagedBenchSession(ssh: session)
        }
    }

    @MainActor
    func makeBenchWindow(size: NSSize, title: String) -> NSWindow {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: screenFrame.minX + 40,
            y: screenFrame.minY + max(40, screenFrame.height - size.height - 40)
        )
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        return window
    }

    @MainActor
    func attachAndWaitReady(_ managed: ManagedBenchSession, in window: NSWindow, scrollback: Int) async throws {
        window.contentView = managed.terminal
        window.contentView?.layoutSubtreeIfNeeded()
        managed.appearanceStore.scrollbackLines = scrollback

        if let ssh = managed.sshSession {
            ssh.isPresented = true
            ssh.start(focusOnConnect: false)
        }
        try await waitForBenchConnection(managed)
        let suffix = String(UUID().uuidString.prefix(8))
        let readyToken = "__AIRTTY_READY_\(suffix)__"
        managed.sendCommand("printf '\\n%s%s\\n' '__AIRTTY_READY_' '\(suffix)__'")
        try await waitForSentinel(readyToken, in: managed, timeout: airTTYRealProcessTestHangLimit)
    }

    @MainActor
    func waitForBenchConnection(_ managed: ManagedBenchSession) async throws {
        if let ssh = managed.sshSession {
            try await waitForAirTTYTerminalState("benchmark SSH", timeout: airTTYRealProcessTestHangLimit,
                                                   diagnostics: { "\(ssh.status) \(ssh.statusText)" }) {
                ssh.status == .connected || ssh.status == .failed
            }
            guard ssh.status == .connected else {
                throw NSError(domain: "AirTTYBench", code: 1, userInfo: [NSLocalizedDescriptionKey: ssh.statusText])
            }
        } else if let local = managed.localSession {
            try await waitForAirTTYTerminalState("benchmark PTY", timeout: airTTYRealProcessTestHangLimit,
                                                   diagnostics: { "connected=\(local.isConnected)" }) {
                local.isConnected || local.createFailure != nil
            }
            if let failure = local.createFailure {
                throw NSError(domain: "AirTTYBench", code: 6, userInfo: [NSLocalizedDescriptionKey: failure.userFacingSummary])
            }
        }
    }

    @MainActor
    func waitForSentinel(_ token: String, in managed: ManagedBenchSession, timeout: Duration) async throws {
        _ = try await waitForTerminalText(token, timeout: timeout, core: { managed.core }) {
            await managed.tailText($0, maxLines: 20)
        }
    }

    @MainActor
    private func trustBenchmarkHost(_ server: ServerDefinition, publicKeyPath: String) async throws {
        let publicKey = try String(contentsOfFile: publicKeyPath, encoding: .utf8)
        let fields = publicKey.split(whereSeparator: \.isWhitespace)
        let blob = try XCTUnwrap(fields.dropFirst().first.flatMap { Data(base64Encoded: String($0)) })
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let fingerprint = "SHA256:" + digest
        let service = connectionService
        let configuration = server.sshConfiguration()
        let target = try configuration.connectionTarget()
        let source = configuration.credentialSource(target: target, registry: nil)
        let entriesBefore = Set(try await service.trust.list().map(\.id))
        addTeardownBlock {
            for entry in try await service.trust.list()
            where entry.source == .app && !entry.hashed && entry.host == server.host &&
                entry.port == server.port && entry.fingerprintSHA256 == fingerprint &&
                !entriesBefore.contains(entry.id) {
                try await service.trust.remove(id: entry.id)
            }
        }
        let updates = await service.events.updates()
        let report = try await withThrowingTaskGroup(of: AirTTYProbeReport?.self) { group in
            group.addTask {
                try await service.test(
                    target, timeoutSeconds: 15,
                    interactive: true, credentialSource: source, requestContext: .init(source: .foreground)
                )
            }
            group.addTask {
                for await state in updates {
                    guard let prompt = state.prompts.values.first(where: {
                        $0.host == server.host && $0.port == server.port && $0.requiresAnswer
                    }) else { continue }
                    let accept = prompt.kind == .hostKeyUnknown && prompt.fingerprint == fingerprint
                    try await service.respond(promptID: prompt.id, .init(accepted: accept))
                    return nil
                }
                return nil
            }
            defer { group.cancelAll() }
            for try await report in group {
                if let report { return report }
            }
            throw CocoaError(.fileReadUnknown)
        }
        if !report.ok { throw NSError(domain: "AirTTYBench", code: 4, userInfo: [NSLocalizedDescriptionKey: report.error]) }
    }
}
