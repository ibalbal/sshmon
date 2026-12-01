import AppKit
import Foundation
import MetalKit
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class TerminalInputLatencyAndCoalescingTests: XCTestCase {

    // MARK: - 1. In-Process Driver Non-Blocking Keystrokes, Output Coalescing & Truthful Per-Stream LinkType

    func testInProcessDriverNonBlockingInputCoalescedOutputAndAuthoritativeStreamLinkType() async throws {
        _ = NSApplication.shared
        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        let mock = AppPerfMockInProcessBackend()
        SSHInProcessCoreRegistry.shared.backend = mock
        defer {
            SSHInProcessCoreRegistry.shared.backend = previousBackend
        }
        await MeshPeerLatencyBroker.shared.clearCache()

        // Peer-level `/v1/status` reports `direct` (11ms), while this specific HOST_SSH stream opens on `relay`.
        mock.statusPeerLinkType = .direct
        mock.statusPeerRTTMs = 11
        mock.enqueueTerminalEvent(.metaJSON(#"{"state":"connected","linkType":"relay"}"#))
        for i in 0..<40 {
            mock.enqueueTerminalEvent(.data(Array("LINE-\(i)\r\n".utf8)))
        }

        let server = ServerDefinition(
            name: "host-ssh-peer",
            host: "127.0.0.1",
            port: 22,
            username: "deploy",
            authentication: .password,
            usesSSHConfig: false,
            peerNodeID: "node-hostssh-01",
            isPeerSelfHost: false,
            sshEngineMode: .native
        )
        let presenter = AuthenticationPresenter()
        let driver = TerminalConnectionDriver(
            server: server,
            jumpHost: nil,
            presenter: presenter,
            useSavedCredentials: { false },
            netdURLProvider: { nil },
            meshControlSocketProvider: { nil },
            ensureMeshDaemonReady: { true },
            selfMeshNodeIDProvider: { "node-self-local" }
        )
        let terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        defer { driver.cancelAll(terminateTerminal: terminal) }

        let connectedExp = expectation(description: "in-process connected")
        let measuredExp = expectation(description: "latency sampled")
        var observedLinkTypes: [MeshLinkType] = []
        var measuredRTT: Int?
        var measuredLink: MeshLinkType?
        var isConnected = false

        driver.startConnection(
            terminal: terminal,
            focusOnConnect: false,
            allowsAuthenticationInteraction: false,
            syncViewportBeforeStart: {},
            onConnected: { _ in
                isConnected = true
                terminal.acceptsShellInput = true
                connectedExp.fulfill()
            },
            onLinkTypeChanged: { link in
                observedLinkTypes.append(link)
            },
            onFailed: { err in
                XCTFail("Unexpected failure: \(err)")
            },
            onDisconnected: nil
        )

        await fulfillment(of: [connectedExp], timeout: 3)
        XCTAssertEqual(observedLinkTypes, [.relay])
        XCTAssertEqual(driver.authoritativeStreamLinkType, .relay)

        // Start latency monitoring and confirm the authoritative per-stream `.relay` is NOT falsely
        // overwritten by peer-level `/v1/status` `.direct`, while fresh RTT (11ms) IS adopted with zero pingPeer!
        driver.startLatencyMonitoring(
            isConnected: { isConnected },
            isPresented: { true },
            onMeasured: { rtt, link in
                measuredRTT = rtt
                measuredLink = link
                measuredExp.fulfill()
            }
        )
        await fulfillment(of: [measuredExp], timeout: 3)
        XCTAssertEqual(measuredRTT, 11)
        XCTAssertEqual(measuredLink, .relay, "Non-migratable stream pinned on relay must keep truthful relay linkType")
        XCTAssertEqual(mock.pingPeerCallCount, 0, "Fresh Disco/QUIC status RTT must avoid active pingPeer stream churn")

        // Wait for coalesced output burst to arrive on main thread.
        for _ in 0..<50 {
            let buf = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            if buf.contains("LINE-39") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let rendered = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(rendered.contains("LINE-0"))
        XCTAssertTrue(rendered.contains("LINE-39"))

        // Block backend writes and verify typing via SSHShellView never blocks @MainActor.
        mock.blockNextWrite = true
        let t0 = DispatchTime.now().uptimeNanoseconds
        terminal.sendSessionBytes(Array("git ".utf8))
        XCTAssertTrue(mock.waitUntilWriteBlocked(timeout: 2))
        terminal.sendSessionBytes(Array("status\r".utf8))
        let mainThreadMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(mainThreadMs, 100.0, "Keystroke submission must never block @MainActor")

        mock.unblockWrite()
        driver.inProcessSession?.flushPendingIOForTesting()
        XCTAssertEqual(String(decoding: mock.writtenBytes, as: UTF8.self), "git status\r")

        // Verify trailing output flushes synchronously before closed callback fires.
        let closedExp = expectation(description: "closed")
        var hadFinalTokenAtClose = false
        driver.stopLatencyMonitoring()
        mock.enqueueTerminalEvent(.data(Array("FINAL-BEFORE-EXIT".utf8)))
        mock.enqueueTerminalEvent(.metaJSON(#"{"state":"exited","exitCode":0}"#))
        let delegateProxy = ClosureProcessDelegate {
            let text = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            hadFinalTokenAtClose = text.contains("FINAL-BEFORE-EXIT")
            closedExp.fulfill()
        }
        terminal.processDelegate = delegateProxy
        await fulfillment(of: [closedExp], timeout: 3)
        XCTAssertTrue(hadFinalTokenAtClose, "Coalesced output must flush before session closed callback runs")
    }

    // MARK: - 2. CoreGraphics Default-Background Overdraw Elimination

    func testCoreGraphicsPlainRowSkipsDefaultBackgroundFillsWhileStyledRowPreservesThem() throws {
        _ = NSApplication.shared
        let view = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 240))
        SSHTerminalAppearance.apply(to: view, fontSize: 13, theme: .p10kDark, isDark: true)
        try view.setUseMetal(false)

        view.feed(text: "plain-default-row\r\n")
        view.feed(text: "\u{1b}[44mcolored-bg-row\u{1b}[0m\r\n")
        view.updateDisplay(notifyAccessibility: false)

        // Render into an offscreen bitmap context to populate `rowRenderCache`.
        let widthPx = 640
        let heightPx = 240
        let bytesPerRow = widthPx * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * heightPx)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: widthPx,
                      height: heightPx,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            let prev = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            view.draw(view.bounds)
            NSGraphicsContext.current = prev
        }

        let term = view.getTerminal()
        let plainLine = try XCTUnwrap(term.getLine(row: 0))
        let coloredLine = try XCTUnwrap(term.getLine(row: 1))
        let plainEntry = try XCTUnwrap(view.rowRenderCache[plainLine.cacheIdentity])
        let coloredEntry = try XCTUnwrap(view.rowRenderCache[coloredLine.cacheIdentity])

        XCTAssertFalse(
            plainEntry.hasBackgroundFills,
            "Plain default-background rows should skip redundant per-run CGContext.fill calls"
        )
        XCTAssertTrue(
            coloredEntry.hasBackgroundFills,
            "Rows with explicit ANSI background color must retain background fills"
        )
    }
}

private final class ClosureProcessDelegate: LocalProcessTerminalViewDelegate {
    let onTerminated: () -> Void
    init(onTerminated: @escaping () -> Void) { self.onTerminated = onTerminated }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { onTerminated() }
}

private final class AppPerfMockInProcessBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InProcessTerminalReadEvent] = []
    private var _writtenBytes: [UInt8] = []
    private var _blockNextWrite = false
    private var _pingPeerCallCount = 0
    private let writeEntered = DispatchSemaphore(value: 0)
    private let writeRelease = DispatchSemaphore(value: 0)

    var statusPeerLinkType: MeshLinkType = .direct
    var statusPeerRTTMs: Int64 = 10

    var blockNextWrite: Bool {
        get { lock.withLock { _blockNextWrite } }
        set { lock.withLock { _blockNextWrite = newValue } }
    }
    var writtenBytes: [UInt8] { lock.withLock { _writtenBytes } }
    var pingPeerCallCount: Int { lock.withLock { _pingPeerCallCount } }

    func enqueueTerminalEvent(_ event: InProcessTerminalReadEvent) {
        lock.withLock { events.append(event) }
    }

    func waitUntilWriteBlocked(timeout: TimeInterval) -> Bool {
        writeEntered.wait(timeout: .now() + timeout) == .success
    }

    func unblockWrite() {
        writeRelease.signal()
    }

    func initialize(stateDirectory: String) throws {}

    func meshCall(requestJSON: String) -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        let action = obj["action"] as? String ?? ""
        if action == "meshControl" {
            let path = obj["path"] as? String ?? ""
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            if path == "/v1/status" {
                let peer = MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-hostssh-01", name: "peer-1", online: true),
                    linkType: statusPeerLinkType,
                    rttMillis: statusPeerRTTMs,
                    rttUpdatedAt: nowMs
                )
                let status = MeshDaemonStatus(running: true, loggedIn: true, peers: [peer])
                let body = String(decoding: (try? MeshJSON.makeEncoder().encode(status)) ?? Data("{}".utf8), as: UTF8.self)
                let env = InProcessMeshControlResponse(ok: true, statusCode: 200, body: body, error: "")
                return String(decoding: (try? MeshJSON.makeEncoder().encode(env)) ?? Data("{}".utf8), as: UTF8.self)
            }
            if path == "/v1/peers/ping" {
                lock.withLock { _pingPeerCallCount += 1 }
                let peer = MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-hostssh-01", name: "peer-1", online: true),
                    linkType: statusPeerLinkType,
                    rttMillis: statusPeerRTTMs,
                    rttUpdatedAt: nowMs
                )
                let body = String(decoding: (try? MeshJSON.makeEncoder().encode(peer)) ?? Data("{}".utf8), as: UTF8.self)
                let env = InProcessMeshControlResponse(ok: true, statusCode: 200, body: body, error: "")
                return String(decoding: (try? MeshJSON.makeEncoder().encode(env)) ?? Data("{}".utf8), as: UTF8.self)
            }
        }
        return #"{"ok":true,"prompts":[]}"#
    }

    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
    func startCollector(requestJSON: String) -> Int64 { 0 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{"state":"stopped"}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }
    func stopCollector(handle: Int64) {}
    func execScript(requestJSON: String) -> String { #"{"ok":true}"# }
    func openTerminal(requestJSON: String) -> Int64 { 501 }

    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent {
        let next = lock.withLock { () -> InProcessTerminalReadEvent? in
            guard !events.isEmpty else { return nil }
            return events.removeFirst()
        }
        if let next { return next }
        Thread.sleep(forTimeInterval: 0.015)
        return .timeout
    }

    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 {
        let shouldBlock = lock.withLock { () -> Bool in
            if _blockNextWrite {
                _blockNextWrite = false
                return true
            }
            return false
        }
        if shouldBlock {
            writeEntered.signal()
            _ = writeRelease.wait(timeout: .now() + 3)
        }
        lock.withLock { _writtenBytes.append(contentsOf: data) }
        return Int32(data.count)
    }

    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
    func closeTerminal(handle: Int64) {}
    func openSFTPFD(requestJSON: String) throws -> Int32 { throw InProcessSSHError.bridgeError("unused") }
}
