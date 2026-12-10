import AppKit
import Darwin
import Foundation
import MetalKit
import QuartzCore
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
@testable import SwiftTerm

/// Opt-in terminal performance baseline harness invoked by `scripts/bench/terminal-bench.sh`.
/// Inactive during normal `./scripts/test-all.sh` runs (`AIRTTY_RUN_TERMINAL_BENCH != "1"`).
/// Uses zero `XCTSkip` calls so normal CI stays clean with no extra skipped tests.
final class TerminalPerformanceBaselineBench: XCTestCase {
    @MainActor private lazy var connectionService = ConnectionClient(transport: UnixSocketTransport())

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
            notes.append("local mode skipped: MAS sandbox build does not allow forkpty LocalPTYSession")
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

            let knownHostsRestore = try installTemporaryKnownHostIfNeeded(
                host: host,
                port: port,
                hostKeyPubPath: hostKeyPub
            )
            defer { knownHostsRestore() }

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
            ? "live display CADisplayLink (\(effectiveTargetFPS) Hz)"
            : "non-ticking/headless display -> \(effectiveTargetFPS) Hz main-thread DispatchSourceTimer + MetalTerminalRenderer.drawNowOnActiveVSync"
        if usedTimerFallback {
            notes.append("当前会话的 CADisplayLink 在 200ms 探测期内未触发（无活跃物理显示输出 / 锁屏或虚拟屏，CVDisplayLink -6661），脚本自动切换至 \(effectiveTargetFPS) Hz 严格主线程 DispatchSourceTimer，并在脏帧/滚动 tick 上同步调用 MetalTerminalRenderer.drawNowOnActiveVSync() 驱动真实 Metal GPU 渲染。")
        }
        let report = BenchReport(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            pid: ProcessInfo.processInfo.processIdentifier,
            hasLiveDisplay: hasLiveDisplay,
            displayMode: displayMode,
            screenMaxFPS: effectiveTargetFPS,
            screenBackingScale: screenScale,
            metalHardwareSupported: SSHTerminalSession.isMetalHardwareSupported,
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
        let localSession: LocalPTYSession?
        let sshSession: SSHTerminalSession?
        let presenter: AuthenticationPresenter?
        private var metalProxy: MetalDrawCounterProxy?
        private weak var originalDelegate: MTKViewDelegate?

        init(local: LocalPTYSession) {
            self.localSession = local
            self.sshSession = nil
            self.presenter = nil
            self.terminal = local.terminal
        }

        init(ssh: SSHTerminalSession, presenter: AuthenticationPresenter) {
            self.localSession = nil
            self.sshSession = ssh
            self.presenter = presenter
            self.terminal = ssh.terminal
        }

        func installMetalCounter() -> MetalDrawCounterProxy? {
            guard let mtkView = terminal.metalView else { return nil }
            if let existing = metalProxy {
                existing.reset()
                return existing
            }
            originalDelegate = mtkView.delegate
            let proxy = MetalDrawCounterProxy(target: originalDelegate)
            mtkView.delegate = proxy
            metalProxy = proxy
            return proxy
        }

        func sendCommand(_ command: String) {
            let bytes = Array((command + "\n").utf8)
            if let cb = terminal.inProcessCallbacks, cb.isRunning() {
                cb.sendData(bytes, .interactive)
                return
            }
            terminal.acceptsShellInput = true
            terminal.send(source: terminal, data: bytes[...])
        }

        func tailText(maxLines: Int = 24) -> String {
            let term = terminal.getTerminal()
            let buf = term.buffer
            let activeEnd = min(buf.lines.count, buf.yBase + buf.y + 1)
            let start = max(0, activeEnd - maxLines)
            var out = ""
            out.reserveCapacity(2048)
            if start < activeEnd {
                for idx in start..<activeEnd {
                    out.append(buf.lines[idx].translateToString(trimRight: true))
                    out.append("\n")
                }
            }
            return out
        }

        func stop() {
            if let mtkView = terminal.metalView, let orig = originalDelegate {
                mtkView.delegate = orig
            }
            metalProxy = nil
            localSession?.stop()
            sshSession?.stop()
            presenter?.cancelAll()
            terminal.changeScrollback(100)
            terminal.removeFromSuperview()
        }
    }

    @MainActor
    func openSession(kind: SessionKind, frame: NSRect, scrollback: Int) async throws -> ManagedBenchSession {
        switch kind {
        case .local:
            let req = WorkbenchLaunchRequest(
                nodeID: WorkbenchNodeItem.localMacNodeID,
                directory: "/tmp",
                preset: .custom,
                customCommand: "env PS1='' /bin/sh"
            )
            let session = LocalPTYSession(request: req, isDemo: false, isDark: true)
            session.terminal.frame = frame
            session.terminal.changeScrollback(scrollback)
            let started = session.start()
            XCTAssertTrue(started, "LocalPTYSession failed to start")
            return ManagedBenchSession(local: session)

        case .ssh(let server, _):
            let presenter = AuthenticationPresenter()
            let session = SSHTerminalSession(
                server: server,
                isDemo: false,
                presenter: presenter,
                useSavedCredentials: { false },
                connectionService: connectionService
            )
            session.shellIntegrationAutoInject = false
            session.scrollbackLimit = scrollback
            session.metalRendererEnabled = SSHTerminalSession.isMetalHardwareSupported
            session.terminal.frame = frame
            session.terminal.changeScrollback(scrollback)
            return ManagedBenchSession(ssh: session, presenter: presenter)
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
    func attachAndWaitReady(_ managed: ManagedBenchSession, in window: NSWindow, scrollback: Int, timeoutSeconds: Double = 20) async throws {
        window.contentView = managed.terminal
        window.contentView?.layoutSubtreeIfNeeded()
        if SSHTerminalSession.isMetalHardwareSupported && !managed.terminal.isUsingMetalRenderer {
            try? managed.terminal.setUseMetal(true)
        }
        managed.terminal.changeScrollback(scrollback)

        if let ssh = managed.sshSession {
            ssh.isPresented = true
            ssh.start(focusOnConnect: false)
            let connectDeadline = CACurrentMediaTime() + timeoutSeconds
            while ssh.status != .connected {
                if ssh.status == .failed {
                    XCTFail("SSHTerminalSession failed to connect: \(ssh.statusText)")
                    throw NSError(domain: "AirTTYBench", code: 1, userInfo: [NSLocalizedDescriptionKey: ssh.statusText])
                }
                if CACurrentMediaTime() > connectDeadline {
                    XCTFail("Timed out waiting for SSHTerminalSession connect (status=\(ssh.status), text=\(ssh.statusText))")
                    throw NSError(domain: "AirTTYBench", code: 2)
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            managed.terminal.changeScrollback(scrollback)
            if SSHTerminalSession.isMetalHardwareSupported && !managed.terminal.isUsingMetalRenderer {
                try? managed.terminal.setUseMetal(true)
            }
        }

        // Wait briefly for shell initialization then verify round-trip echo sentinel
        // (split literal so TTY input echo cannot match before command execution).
        try await Task.sleep(for: .milliseconds(250))
        let suffix = String(UUID().uuidString.prefix(8))
        let readyToken = "__AIRTTY_READY_\(suffix)__"
        managed.sendCommand("printf '\\n%s%s\\n' '__AIRTTY_READY_' '\(suffix)__'")
        try await waitForSentinel(readyToken, in: managed, timeoutSeconds: timeoutSeconds)
    }

    @MainActor
    func waitForSentinel(_ token: String, in managed: ManagedBenchSession, timeoutSeconds: Double) async throws {
        let deadline = CACurrentMediaTime() + timeoutSeconds
        while CACurrentMediaTime() < deadline {
            if managed.tailText(maxLines: 20).contains(token) {
                return
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        let tail = managed.tailText(maxLines: 10)
        throw NSError(
            domain: "AirTTYBench",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Timeout waiting for sentinel \(token); tail=\(tail)"]
        )
    }

    // MARK: - Known Hosts Helper (ephemeral loopback only)

    private func installTemporaryKnownHostIfNeeded(host: String, port: Int, hostKeyPubPath: String) throws -> () -> Void {
        guard !hostKeyPubPath.isEmpty, FileManager.default.fileExists(atPath: hostKeyPubPath) else {
            return {}
        }
        let pubRaw = try String(contentsOfFile: hostKeyPubPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = pubRaw.split(separator: " ")
        guard parts.count >= 2 else { return {} }
        let hostToken = port == 22 ? host : "[\(host)]:\(port)"
        let entry = "\(hostToken) \(parts[0]) \(parts[1])\n"

        let url = SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: url)
        let existed = FileManager.default.fileExists(atPath: url.path)
        let originalData = try? Data(contentsOf: url)
        var updated = originalData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if !updated.isEmpty && !updated.hasSuffix("\n") { updated.append("\n") }
        updated.append(entry)
        try updated.write(to: url, atomically: true, encoding: .utf8)

        return {
            if existed, let originalData {
                try? originalData.write(to: url, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

}
