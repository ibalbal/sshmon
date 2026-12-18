import AppKit
import Foundation
import MetalKit
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class TerminalInputLatencyAndCoalescingTests: XCTestCase {

    // MARK: - 1. Nonblocking PTY Input, Output Coalescing and Observed Route

    func testManagedPTYKeepsInputResponsiveAndReportsItsOwnRoute() async throws {
        _ = NSApplication.shared
        let relay = AirTTYRoute(
            kind: .meshRelay, engine: .sshcore, rttMs: 11, peerService: .hostSSH, observedAt: Date()
        )
        let direct = AirTTYRoute(
            kind: .meshDirect, engine: .sshcore, rttMs: 3, peerService: .hostSSH, observedAt: Date()
        )
        let service = FakeConnectionService(defaultRoute: direct)
        service.scriptPTYOutputStrings([(0..<40).map { "LINE-\($0)\r\n" }])
        let server = ServerDefinition(
            name: "host-ssh-peer", host: "127.0.0.1", port: 22, username: "deploy",
            authentication: .password, usesSSHConfig: false, peerNodeID: "node-hostssh-01",
            isPeerSelfHost: false, peerRouteMode: .hostSSH
        )
        let session = SSHTerminalSession(
            server: server, isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let terminal = session.terminal
        terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        let output = observeAirTTYTerminalOutput(terminal, containing: "LINE-39")

        let pty = try await openAirTTYTestTerminal(session, using: service, route: relay)
        await service.emitRouteUpdate(direct, forSession: "other-attachment")
        XCTAssertEqual(session.connectionRoute, relay)
        XCTAssertEqual(session.meshRouteKind, .meshRelay)
        XCTAssertEqual(session.latencyMilliseconds, 11)
        XCTAssertTrue(service.plannedTargets.isEmpty, "The terminal reads the active route without planning or probing")

        try await nextAirTTYTestEvent(output, "PTY burst rendered")
        let rendered = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(rendered.contains("LINE-0"))
        XCTAssertTrue(rendered.contains("LINE-39"))

        let (firstWrite, firstWriteSignal) = AsyncStream<Data>.makeStream()
        let (secondWrite, secondWriteSignal) = AsyncStream<Data>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        defer { releaseSignal.finish() }
        let firstBytes = Data("git ".utf8)
        let secondBytes = Data("status\r".utf8)
        pty.setWriteAction { bytes in
            if bytes == firstBytes {
                firstWriteSignal.yield(bytes)
                var gate = release.makeAsyncIterator()
                _ = await gate.next()
            } else if bytes == secondBytes {
                secondWriteSignal.yield(bytes)
            }
        }

        var start = ContinuousClock.now
        terminal.sendSessionBytes(Array(firstBytes))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(100))
        let first = try await nextAirTTYTestEvent(firstWrite, "first write reached PTY")
        XCTAssertEqual(first, firstBytes)

        start = ContinuousClock.now
        terminal.sendSessionBytes(Array(secondBytes))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(100), "A suspended PTY write must never block typing")
        releaseSignal.finish()
        let second = try await nextAirTTYTestEvent(secondWrite, "second write reached PTY")
        XCTAssertEqual(second, secondBytes)
        XCTAssertEqual(pty.writtenData, [firstBytes, secondBytes])

        pty.emitOutput("FINAL-BEFORE-EXIT")
        pty.finishOutput()
        try await waitForAirTTYTerminalState("PTY exited") { session.status == .ended }
        let atExit = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(atExit.contains("FINAL-BEFORE-EXIT"), "Coalesced output must be rendered before the session ends")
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
